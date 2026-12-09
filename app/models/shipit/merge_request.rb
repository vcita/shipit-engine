# frozen_string_literal: true

module Shipit
  class MergeRequest < ApplicationRecord
    include DeferredTouch

    MERGE_REQUEST_FIELD = 'Merge-Requested-By'

    WAITING_STATUSES = %w(fetching pending).freeze
    QUEUED_STATUSES = %w(pending revalidating).freeze
    REJECTION_REASONS = %w(
      ci_missing ci_failing merge_conflict requires_rebase with_merge_request_issue not_mergeable train_culprit
      ticket_failed ticket_missing
    ).freeze
    MERGEABILITY_TIMEOUT = 10.minutes
    MAX_TRAIN_CONFLICTS = 3
    TICKET_TIMEOUT = 60.minutes
    InvalidTransition = Class.new(StandardError)
    NotReady = Class.new(StandardError)

    class StatusChecker < Status::Group
      def initialize(commit, statuses, deploy_spec)
        @deploy_spec = deploy_spec
        super(commit, statuses)
      end

      private

      attr_reader :deploy_spec

      def reject_hidden(statuses)
        statuses.reject { |s| ignored_statuses.include?(s.context) }
      end

      def reject_allowed_to_fail(statuses)
        statuses.reject { |s| ignored_statuses.include?(s.context) }
      end

      def ignored_statuses
        deploy_spec&.merge_request_ignored_statuses || []
      end

      def required_statuses
        deploy_spec&.merge_request_required_statuses || []
      end
    end

    belongs_to :stack
    belongs_to :head, class_name: 'Shipit::Commit', optional: true
    belongs_to :base_commit, class_name: 'Shipit::Commit', optional: true
    belongs_to :merge_requested_by, class_name: 'Shipit::User', optional: true
    has_one :merge_commit, class_name: 'Shipit::Commit'

    has_many :predictive_merge_request
    has_many :with_merge_requests, class_name: 'Shipit::MergeRequest', foreign_key: :merge_request_id
    belongs_to :with_parent_merge_request, class_name: 'Shipit::MergeRequest', foreign_key: :merge_request_id, optional: true

    deferred_touch stack: :updated_at

    validates :number, presence: true, uniqueness: { scope: :stack_id }

    scope :root, -> { where(merge_request_id: nil) }
    scope :waiting, -> { where(merge_status: WAITING_STATUSES) }
    scope :pending, -> { where(merge_status: 'pending') }
    scope :to_be_merged, -> { pending.root.order(merge_requested_at: :asc) }
    scope :queued, -> { where(merge_status: QUEUED_STATUSES).order(merge_requested_at: :asc) }

    scope :emergency_mode, -> { where(mode: Pipeline::MERGE_SINGLE_EMERGENCY) }
    scope :mode, ->(mode) { where(:mode => mode) }

    def with_all
      ([self] + with_merge_requests).each do |merge_request|
        yield merge_request
      end
    end

    def root?
      !with_parent_merge_request
    end

    after_save :record_merge_status_change
    after_commit :emit_hooks

    state_machine :merge_status, initial: :fetching do
      state :fetching
      state :pending
      state :rejected
      state :canceled
      state :merged
      state :revalidating

      event :fetched do
        transition fetching: :pending
      end

      event :reject do
        transition pending: :rejected
      end

      event :revalidate do
        transition pending: :revalidating
      end

      event :cancel do
        transition any => :canceled
      end

      event :complete do
        transition pending: :merged
      end

      event :retry do
        transition %i(rejected canceled revalidating) => :pending
      end

      before_transition rejected: any do |pr|
        pr.rejection_reason = nil
      end

      before_transition %i(fetching rejected canceled) => :pending do |pr|
        pr.merge_requested_at = Time.now.utc
      end

      before_transition any => :pending do |pr|
        pr.revalidated_at = Time.now.utc
      end

      before_transition %i(pending) => :merged do |pr|
        Stack.increment_counter(:undeployed_commits_count, pr.stack_id)
      end

      after_transition any => %i(pending merged rejected canceled) do |mr|
        mr.set_metrics
      end

      after_transition any => :canceled do |mr|
        mr.instance_variable_set(:@left_queue, true)
      end

      after_transition any => %i(canceled rejected) do |mr|
        mr.end_ticket_wait
      end
    end

    after_commit :stop_running_build

    def set_metrics
      labels = {
        pipeline: stack.pipeline.try(:id).to_s,
        stack: stack.repository.full_name,
        mode: mode,
        status: merge_status.to_s,
      }
      seconds = (updated_at - created_at).to_i
      ApplicationMetrics.increment_counter(:merge_requests_count, labels)
      ApplicationMetrics.increment_counter(:merge_requests_duration_seconds_sum, labels, seconds)
      labels = { pipeline: stack.pipeline.try(:id).to_s, stack: stack.repository.full_name }
      count_pending_prs = MergeRequest.where(stack: stack.id).pending.root.count
      ApplicationMetrics.set_gauge(:merge_requests_gauge, labels, count_pending_prs)
    rescue Exception => e
      puts "Shipit::MergeRequest#set_metrics - Error: #{e.message}"
    end

    def self.schedule_merges
      Shipit::Stack.where(merge_queue_enabled: true).find_each(&:schedule_merges)
    end

    def self.extract_number(stack, number_or_url)
      case number_or_url
      when /\A#?(\d+)\z/
        $1.to_i
      when %r{\Ahttps://#{Regexp.escape(Shipit.github.domain)}/([^/]+)/([^/]+)/pull/(\d+)}
        return unless $1.downcase == stack.repo_owner.downcase
        return unless $2.downcase == stack.repo_name.downcase
        $3.to_i
      end
    end

    def self.request_merge!(stack, number, user, mode = Pipeline::MERGE_MODE_DEFAULT, with = [])
      if !stack.pipeline && (mode != Pipeline::MERGE_MODE_DEFAULT || with.present?)
        error_msg = "mode/with are not support for non-pipelined stacks (#{stack.id}/#{mode}/#{with})"
        raise ArgumentError, error_msg
      end

      merge_request = nil
      transaction do
        merge_request = request_merge(stack, number, user)
        merge_request.ensure_not_in_running_build!
        if merge_request.merged_by_shipit?
          raise ArgumentError, "Pull Request ##{number} was already merged by Shipit."
        end

        # 60 sec to do our thing
        stack.pipeline.sync_lock.lock do
          if merge_request.with_parent_merge_request.present?
            merge_request.with_parent_merge_request = nil
          end
          merge_request.mode = mode if merge_request.mode != mode

          # Validate
          errors = []
          final_with_merge_requests = []
          with.each do |with_stack, with_prs|
            with_prs.each do |with_number|
              with_merge_request = request_merge(with_stack, with_number, user)
              with_name = "Pull Request ('#{with_stack.repository.full_name}/pull/#{with_number}')"
              if (build = with_merge_request.current_build!)
                errors << "#{with_name} #{in_running_build_message(build)}"
              elsif with_merge_request.merged_by_shipit?
                errors << "#{with_name} was already merged by Shipit."
              # Check that both root and with PRs belongs to the same pipeline
              elsif merge_request.stack.pipeline != with_merge_request.stack.pipeline
                errors << "Pull Request ('#{stack.repository.full_name}/pull/#{with_number}') is not mergable, it belongs to a different Pipeline."
              else
                final_with_merge_requests << with_merge_request
              end
            end
          end

          # Allow remove with_* only if its closed
          removed_merged_requests = merge_request.with_merge_requests - final_with_merge_requests
          removed_merged_requests.each do |removed_merged_request|
            removed_merged_request.with_parent_merge_request = nil
          end

          raise ArgumentError, "invalid reason merge request: #{errors.split("\n")}" if errors.any?
          return abort if Pipeline::MERGE_MODE_DRY_RUN == mode

          # Update new requirements
          merge_request.with_merge_requests = final_with_merge_requests

        end if stack.pipeline
      end

      merge_request.save!
      merge_request.try(:schedule_refresh!)

      merge_request
    end

    def reject!(reason)
      unless REJECTION_REASONS.include?(reason)
        raise ArgumentError, "invalid reason: #{reason.inspect}, must be one of: #{REJECTION_REASONS.inspect}"
      end
      self.rejection_reason = reason.presence
      super()
      true
    end

    def reject_unless_mergeable!
      return reject!('merge_conflict') if merge_conflict?
      return reject!('ci_missing') if any_status_checks_missing?
      # TODO: check why previous pipeline cause ci_failing
      # return reject!('ci_failing') if any_status_checks_failed?
      return reject!('requires_rebase') if stale?
      false
    end

    def merge!
      raise InvalidTransition unless pending?

      raise NotReady if not_mergeable_yet?

      Shipit.github.api.merge_pull_request(
        stack.github_repo_name,
        number,
        merge_message,
        sha: head.sha,
        commit_message: 'Merged by Shipit',
        merge_method: stack.merge_method,
      )
      begin
        if Shipit.github.api.pull_requests(stack.github_repo_name, base: branch).empty?
          Shipit.github.api.delete_branch(stack.github_repo_name, branch)
        end
      rescue Octokit::UnprocessableEntity
        # branch was already deleted somehow
      end
      complete!
      true
    rescue Octokit::MethodNotAllowed # merge conflict
      reject!('merge_conflict')
      false
    rescue Octokit::Conflict # shas didn't match, PR was updated.
      raise NotReady
    end

    def all_status_checks_passed?
      return true #TODO: to remove it
      return false unless head
      StatusChecker.new(head, head.statuses_and_check_runs, stack.cached_deploy_spec).success?
    end

    def any_status_checks_failed?
      status = StatusChecker.new(head, head.statuses_and_check_runs, stack.cached_deploy_spec)
      status.failure? || status.error?
    end

    def any_status_checks_missing?
      StatusChecker.new(head, head.statuses_and_check_runs, stack.cached_deploy_spec).statuses.present? &&
      StatusChecker.new(head, head.statuses_and_check_runs, stack.cached_deploy_spec).missing?
    end

    def waiting?
      WAITING_STATUSES.include?(merge_status)
    end

    def need_revalidation?
      timeout = stack.cached_deploy_spec&.revalidate_merge_requests_after
      return false unless timeout
      (revalidated_at + timeout).past?
    end

    def merge_conflict?
      mergeable == false
    end

    def not_mergeable_yet?
      mergeable.nil?
    end

    # After the base branch moves, GitHub returns `mergeable: null` until it computes mergeability again.
    def waiting_for_mergeability?
      key = "MergeRequest::mergeable_unknown_since_#{id}"
      unless not_mergeable_yet?
        Shipit.redis.del(key)
        return false
      end
      Shipit.redis.set(key, Time.now.to_i, nx: true, ex: 1.day.to_i)
      Time.now.to_i - Shipit.redis.get(key).to_i < MERGEABILITY_TIMEOUT
    end

    # [:passed | :failed | :waiting, the ticket checks that are not green on the head commit,
    # the ticket checks without a result or a run on the head commit]
    def ticket
      @ticket ||= begin
        checks = stack.cached_deploy_spec&.ticket_checks || []
        latest = checks.any? && head ? latest_ticket_statuses : {}
        failed = checks.select { |check| (latest[check]&.failure? || latest[check]&.error?) && !rerun?(latest[check]) }
        waiting = checks.reject { |check| latest[check]&.success? }
        missing = checks.reject { |check| latest.key?(check) }
        if failed.any?
          [:failed, failed, missing]
        elsif waiting.any?
          [:waiting, waiting, missing]
        else
          [:passed, [], []]
        end
      end
    end

    def waiting_for_ticket?
      ticket.first == :waiting
    end

    # True for a pull request that left the queue for failed ticket checks on this commit and is
    # in the queue again: the second /shipit asks for one more run of those checks.
    def ticket_rerun_due?
      Shipit.redis.get(ticket_failed_key).present?
    end

    def note_ticket_failure
      Shipit.redis.set(ticket_failed_key, Time.now.to_f, ex: 1.day.to_i)
    end

    # The old failures do not count from now on, so the pull request waits for the new results.
    def start_ticket_rerun(checks)
      Shipit.redis.del(ticket_failed_key)
      Shipit.redis.set(ticket_rerun_key, Time.now.to_f, ex: 1.day.to_i)
      ticket_wait_started?
      @ticket = nil
      TicketRun.request(stack, sha: head.sha, branch: branch, checks: checks, force: true)
    end

    # True on the first call for a head commit, so the caller can comment one time.
    def ticket_wait_started?
      Shipit.redis.set(ticket_wait_key, Time.now.to_i, nx: true, ex: 1.day.to_i)
    end

    def ticket_timed_out?
      since = Shipit.redis.get(ticket_wait_key)
      since.present? && Time.now.to_i - since.to_i >= TICKET_TIMEOUT
    end

    # A later /shipit on the same commit starts a new wait.
    def end_ticket_wait
      Shipit.redis.del(ticket_wait_key)
    end

    # A build that runs asks one time a minute, and a ticket that passed does not change.
    def ticket_passed?
      Shipit.redis.get(ticket_passed_key).present?
    end

    def note_ticket_passed
      end_ticket_wait
      Shipit.redis.set(ticket_passed_key, 1, ex: 1.day.to_i)
      true
    end

    def forget_ticket_pass
      Shipit.redis.del(ticket_passed_key)
    end

    def schedule_refresh!
      RefreshMergeRequestJob.perform_later(self)
    end

    def closed?
      state == "closed"
    end

    def merged_upstream?
      closed? && merged_at
    end

    def refresh!
      update!(github_pull_request: Shipit.github.api.pull_request(stack.github_repo_name, number))
      head.refresh_statuses!
      fetched! if fetching?
      @comparison = nil
      @ticket = nil
    end

    def github_pull_request=(github_pull_request)
      self.github_id = github_pull_request.id
      self.api_url = github_pull_request.url
      self.title = github_pull_request.title
      self.state = github_pull_request.state
      self.mergeable = github_pull_request.mergeable
      self.additions = github_pull_request.additions
      self.deletions = github_pull_request.deletions
      self.branch = github_pull_request.head.ref
      self.head = find_or_create_commit_from_github_by_sha!(github_pull_request.head.sha, detached: true)
      self.merged_at = github_pull_request.merged_at
      self.base_ref = github_pull_request.base.ref
      self.base_commit = find_or_create_commit_from_github_by_sha!(github_pull_request.base.sha, detached: true)
    end

    def merge_message
      return title unless merge_requested_by
      "#{title}\n\n#{MERGE_REQUEST_FIELD}: #{merge_requested_by.login}\n"
    end

    def stale?
      return false unless base_commit
      spec = stack.cached_deploy_spec
      if max_branch_age = spec.max_divergence_age
        return true if Time.now.utc - head.committed_at > max_branch_age
      end
      if commit_count_limit = spec.max_divergence_commits
        return true if comparison.behind_by > commit_count_limit
      end
      false
    end

    def comparison
      @comparison ||= Shipit.github.api.compare(
        stack.github_repo_name,
        base_ref,
        head.sha,
      )
    end

    def commits_count
      comparison.ahead_by.to_i
    rescue Octokit::Error, Faraday::Error => e
      Rails.logger.warn("Merge request #{id}: could not count its commits: #{e.message}")
      1
    end

    # A merge that fails for another reason than a conflict with the train would keep the pull
    # request in the queue for ever, so the retries have a limit.
    def requeue_after_conflict!(predictive_build)
      key = "MergeRequest::train_conflicts_#{id}_#{head_id}"
      count = Shipit.redis.incr(key)
      Shipit.redis.expire(key, 1.day.to_i)
      return false if count > MAX_TRAIN_CONFLICTS

      if count == 1
        set_comment("This pull request does not merge on top of the pull requests before it in " \
                    "CI #{predictive_build.id}. It stays in the merge queue, and Shipit tries it again " \
                    "in the next train.")
      end
      true
    end

    def set_comment(msg)
      Shipit.github.api.add_comment(stack.repository.full_name, number, msg) if msg
    end

    # The predictive build that still tests this pull request, if any. A waiting predictive
    # merge request of a build that already ended is a leftover, so it is released here.
    def current_build!
      predictive_merge_request.waiting.each do |pmr|
        build = pmr.predictive_branch&.predictive_build
        return build if build && PredictiveBuild::WIP_STATUSES.include?(build.status)
        pmr.canceled
      end
      nil
    end

    def ensure_not_in_running_build!
      build = current_build!
      raise ArgumentError, "Pull Request ##{number} #{self.class.in_running_build_message(build)}" if build
    end

    # A cancel during the push merges the commits that the CI tested, but not the commits pushed
    # after them, so a pull request whose head Shipit has not merged can run again.
    def merged_by_shipit?
      completed = predictive_merge_request.completed
      return false unless completed.exists?
      return true if merged?

      begin
        refresh! # The stored head can be older than the last push.
      rescue Octokit::Error, Faraday::Error => e
        Rails.logger.warn("Merge request #{id}: could not refresh before /shipit: #{e.message}")
      end
      completed.where(head_id: head_id).exists?
    end

    def self.in_running_build_message(build)
      minutes = ((Time.now - build.created_at) / 60).to_i
      "is still in CI #{build.id} (#{build.status}, started #{minutes} minutes ago). " \
        "If it was canceled, closed or got new commits, Shipit stops that CI within a minute. Try again after that."
    end

    # A CI that stopped without a code failure rejects its pull requests. The next /shipit within
    # this time puts the pull request back at its old place in the queue.
    KEEP_QUEUE_PLACE_FOR = 1.day

    def keep_queue_place!
      return unless merge_requested_at
      # nx: a second failure before the next /shipit keeps the first, older place.
      Shipit.redis.set(queue_place_key, merge_requested_at.to_f, ex: KEEP_QUEUE_PLACE_FOR.to_i, nx: true)
    end

    def restore_queue_place!
      kept = Shipit.redis.get(queue_place_key)
      return unless kept
      Shipit.redis.del(queue_place_key)
      update!(merge_requested_at: Time.at(kept.to_f).utc)
    end

    private

    def ticket_wait_key
      "MergeRequest::ticket_waiting_since_#{id}_#{head_id}"
    end

    def ticket_passed_key
      "MergeRequest::ticket_passed_#{id}_#{head_id}"
    end

    def ticket_failed_key
      "MergeRequest::ticket_failed_#{id}_#{head_id}"
    end

    def ticket_rerun_key
      "MergeRequest::ticket_rerun_#{id}_#{head_id}"
    end

    # A result from before the last rerun of the ticket checks.
    def rerun?(status)
      rerun_at = Shipit.redis.get(ticket_rerun_key)
      rerun_at.present? && status.created_at.to_f < rerun_at.to_f
    end

    # refresh! loads the commit statuses but not the check runs.
    def latest_ticket_statuses
      begin
        head.refresh_check_runs!
      rescue Octokit::Error, Faraday::Error => e
        Rails.logger.warn("Merge request #{id}: could not refresh the check runs: #{e.message}")
      end
      check_runs = head.check_runs.reload.sort_by { |check_run| -check_run.github_id.to_i }
      latest = (head.statuses.reload.to_a + check_runs).uniq(&:context).index_by(&:context)
      latest.reject do |_, status|
        # A canceled run is not a result of the commit: a newer build replaced it, or someone stopped it.
        canceled = status.is_a?(CheckRun) && status.conclusion.in?(%w(cancelled stale))
        # A build that Jenkins lost never reports its end, so its check stays in progress for ever.
        lost = status.pending? && status.created_at < TICKET_TIMEOUT.ago
        canceled || lost
      end
    end

    def queue_place_key
      "merge_request:#{id}:kept_queue_place"
    end

    def stop_running_build
      return unless @left_queue
      @left_queue = nil
      ProcessPipelineBuildJob.perform_later(stack.pipeline) if stack.pipeline
    end

    def self.request_merge(stack, number, user)
      now = Time.now.utc
      merge_request = begin
        create_with(
          merge_requested_at: now,
          merge_requested_by: user.presence,
        ).find_or_create_by!(
          stack: stack,
          number: number,
        )
      rescue ActiveRecord::RecordNotUnique
        retry
      end
      merge_request.update!(merge_requested_by: user.presence)
      if merge_request.rejected? || merge_request.canceled? || merge_request.revalidating?
        was_rejected = merge_request.rejected?
        merge_request.retry!
        merge_request.restore_queue_place! if was_rejected
      end
      merge_request
    end


    def record_merge_status_change
      @merge_status_changed ||= saved_change_to_attribute?(:merge_status)
    end

    def emit_hooks
      return unless @merge_status_changed
      @merge_status_changed = nil
      Hook.emit('merge', stack, merge_request: self, status: merge_status, stack: stack)
    end

    def find_or_create_commit_from_github_by_sha!(sha, attributes)
      stack.commits.find_or_create_from_github_by_sha!(stack.github_repo_name, sha, attributes)
    end
  end
end
