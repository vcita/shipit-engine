# frozen_string_literal: true

module Shipit
  class PredictiveBuild < Record
    include VerifyPollStrikes
    include LostTaskReport
    include CleanupAbort
    belongs_to :pipeline
    has_many :predictive_build_tasks
    has_many :predictive_branches
    has_many :ci_jobs_statuses
    belongs_to :culprit_merge_request, class_name: 'Shipit::MergeRequest', optional: true

    WAITING_STATUSES = %w(pending).freeze
    WIP_STATUSES = %w(pending branched tasks_running tasks_completed waiting_for_merging).freeze
    FAILED_TASK_LOG_LINES = 30

    state_machine :status, initial: :pending do
      state :pending
      state :branched
      state :tasks_running
      state :tasks_completed
      state :failed_commits_validation
      state :waiting_for_merging
      state :merging_failed
      state :completed
      state :failed
      state :rejected
      state :canceled

      event :branched do
        transition any => :branched
      end

      event :tasks_running do
        transition any => :tasks_running
      end

      event :tasks_completed do
        transition any => :tasks_completed
      end

      event :failed_commits_validation do
        transition any => :failed_commits_validation
      end

      event :waiting_for_merging do
        transition any => :waiting_for_merging
      end

      event :merging_failed do
        transition any => :merging_failed
      end

      event :completed do
        transition any => :completed
      end

      event :failed do
        transition any => :failed
      end

      event :reject do
        transition any => :rejected
      end

      event :cancel do
        transition any => :canceled
      end

      after_transition any => %i(completed failed rejected canceled) do |predictive_build|
        predictive_build.set_metrics
      end
    end

    state_machine :ci_stack_status, initial: :ci_stack_pending do
      state :ci_stack_pending
      state :ci_stack_running
      state :ci_stack_completed
      state :ci_stack_failed
      state :ci_stack_rejected
      state :ci_stack_canceled

      event :ci_stack_pending do
        transition any => :ci_stack_pending
      end
      event :ci_stack_running do
        transition any => :ci_stack_running
      end
      event :ci_stack_completed do
        transition any => :ci_stack_completed
      end
      event :ci_stack_failed do
        transition any => :ci_stack_failed
      end
      event :ci_stack_rejected do
        transition any => :ci_stack_rejected
      end
      event :ci_stack_canceled do
        transition any => :ci_stack_canceled
      end
    end

    state_machine :ci_pipeline_status, initial: :ci_pipeline_pending do
      state :ci_pipeline_pending
      state :ci_pipeline_running
      state :ci_pipeline_verification
      state :ci_pipeline_verifying
      state :ci_pipeline_completed
      state :ci_pipeline_failed
      state :ci_pipeline_rejected
      state :ci_pipeline_canceling
      state :ci_pipeline_canceled

      event :ci_pipeline_pending do
        transition any => :ci_pipeline_pending
      end
      event :ci_pipeline_running do
        transition any => :ci_pipeline_running
      end
      event :ci_pipeline_verification do
        transition any => :ci_pipeline_verification
      end
      event :ci_pipeline_verifying do
        transition any => :ci_pipeline_verifying
      end
      event :ci_pipeline_completed do
        transition any => :ci_pipeline_completed
      end
      event :ci_pipeline_failed do
        transition any => :ci_pipeline_failed
      end
      event :ci_pipeline_rejected do
        transition any => :ci_pipeline_rejected
      end
      event :ci_pipeline_canceling do
        transition any => :ci_pipeline_canceling
      end
      event :ci_pipeline_canceled do
        transition any => :ci_pipeline_canceled
      end
    end

    def set_metrics
      labels = {pipeline: pipeline.id.to_s, status: status.to_s}
      seconds = (updated_at - created_at).to_i
      ApplicationMetrics.increment_counter(:shipit_predictive_build_count, labels)
      ApplicationMetrics.increment_counter(:shipit_predictive_build_duration_seconds_sum, labels, seconds)
    rescue Exception => e
      puts "Shipit::PredictiveBuild#set_metrics - Error: #{e.message}"
    end

    def build_failed?
      ci_stack_tasks_failed? || ci_pipeline_tasks_failed?
    end

    def ci_stack_tasks_failed?
      ci_stack_failed? || ci_stack_rejected? || ci_stack_canceled?
    end

    def ci_stack_tasks_running?
      ci_stack_running? || ci_stack_pending?
    end

    def ci_pipeline_tasks_failed?
      ci_pipeline_failed? || ci_pipeline_rejected? || ci_pipeline_canceled?
    end

    def ci_pipeline_tasks_running?
      ci_pipeline_pending? || ci_pipeline_running? || ci_pipeline_verification? || ci_pipeline_verifying?
    end

    def tasks_completed?
      ci_pipeline_completed? && ci_stack_completed?
    end

    def new_pipeline_task_type
      if ci_pipeline_pending?
        :run
      elsif ci_pipeline_verification? || ci_pipeline_verifying?
        :verify
      elsif ci_pipeline_canceling?
        :abort
      else
        false
      end
    end

    def train?
      mode == Pipeline::MERGE_MODE_TRAIN && predictive_branches.any? { |p_branch| p_branch.stack.train? }
    end

    # With one pull request there is no culprit to find, so the build fails as in single mode.
    def red_train?
      return false unless train?

      waiting_predictive_merge_requests.map(&:merge_request).count(&:root?) > 1
    end

    def in_emergency_mode?
      mode == Pipeline::MERGE_MODE_EMERGENCY
    end

    def update_status(task)
      pipeline_task_status = task.status.to_sym
      predictive_task_type = task.predictive_task_type.to_sym
      # aborting_tasks stops the run step on purpose, so its end is not a CI result.
      # The run step can start a Jenkins job after the abort step, so the abort runs again.
      if predictive_task_type == :run && (ci_pipeline_canceling? || ci_pipeline_canceled?)
        schedule_cleanup_abort if task.finished?
        return
      end
      return cleanup_abort_ended(task) if cleanup_abort?(task)

      status, jobs, no_match_message = Shipit::PredictiveBuild.parse_task_output(task)
      upsert_ci_job_statuses(jobs)

      pipeline_tasks_cache_key = "PredictiveBuild::update_status_#{id}"
      if no_match_message
        Shipit.redis.incr(pipeline_tasks_cache_key)
        pipeline_task_status = :failed if Shipit.redis.get(pipeline_tasks_cache_key).to_i > 3
      else
        Shipit.redis.del(pipeline_tasks_cache_key) if Shipit.redis.get(pipeline_tasks_cache_key).present?
      end

      unless [:success, :pending, :running].include? pipeline_task_status
        schedule_cleanup_abort if predictive_task_type == :abort
        # Only a LOST poll (reaped as zombie => :error, hung => :timedout) is
        # tolerated with strikes — it says nothing about the CI itself and the
        # next cron tick re-polls anyway. A :failed poll is the script exiting
        # non-zero on a real CI failure and must fail the run immediately.
        if predictive_task_type == :verify && [:error, :timedout].include?(pipeline_task_status)
          return pipeline_task_failed(task) if verify_poll_strike! > MAX_VERIFY_POLL_STRIKES
          Rails.logger.warn("Predictive build #{id}: verify task #{task.id} ended #{pipeline_task_status}, keeping CI status and waiting for next poll")
          return
        end
        return pipeline_task_failed(task)
      end
      # Only a completed successful poll proves the CI is healthy; a freshly
      # created (:pending) task must not reset the consecutive-failure count.
      clear_verify_poll_strikes if predictive_task_type == :verify && pipeline_task_status == :success

      if predictive_task_type == :run
        ci_pipeline_running       if pipeline_task_status == :running || pipeline_task_status == :pending
        ci_pipeline_verification  if pipeline_task_status == :success
      elsif predictive_task_type == :verify
        ci_pipeline_verifying     if pipeline_task_status == :running || pipeline_task_status == :pending || status == :running
        ci_pipeline_completed     if pipeline_task_status == :success && status == :success
        pipeline_task_failed(task) if pipeline_task_status == :success && status == :aborted
      elsif predictive_task_type == :abort
        ci_pipeline_canceling     if pipeline_task_status == :running || pipeline_task_status == :pending
        cancel                    if pipeline_task_status == :success
      end
    end

    def upsert_ci_job_statuses(jobs)
      ci_jobs_statuses.each do |job_status|
        if jobs[job_status.name].present?
          job_status.update_status(jobs[job_status.name][:status].downcase.to_sym)
          jobs.delete(job_status.name)
        end
      end

      if jobs.any?
        jobs.each do |name, params|
          Shipit::CiJobsStatus.create!(predictive_build_id: self.id,
                                       name: params[:job_name],
                                       status: CiJobsStatus.status_for(params[:status]),
                                       link: params[:link])
        end
      end
    end

    def self.parse_task_output(task)
      no_match_message = false
      jobs = {}
      statuses = {aborted: 0, running: 0, success: 0}
      task.chunks.each do |chunk|
        if chunk.text.include?('job_name:') && chunk.text.include?('link:') && chunk.text.include?('status:')
          cmd = {}
          start_index = chunk.text.index('job_name:')
          text = chunk.text[start_index..-1]
          text.split(' ').each do |substr|
            substr_arr = substr.split(':')
            cmd[substr_arr.first.to_sym] = substr_arr.last if substr_arr.first.in?(['job_name', 'link', 'status'])
          end
          jobs[cmd[:job_name]] = cmd
          statuses[cmd[:status].downcase.to_sym] += 1 if statuses[cmd[:status].downcase.to_sym].present?
        end
        if chunk.text.include?('No match found')
          no_match_message = true
        end
      end

      return :aborted, jobs, no_match_message if statuses[:aborted] > 0
      return :running, jobs, no_match_message if statuses[:running] > 0
      return :success, jobs, no_match_message if statuses[:success] > 0
      return false, jobs, no_match_message
    end

    def update_completed_requests
      predictive_branches.each do |p_branch|
        p_branch.update_completed_requests
      end
    end

    def pipeline_task_failed(task = nil)
      log_failure_without_job_status(task)
      ci_pipeline_failed
      RedTrain.new(self).resolve(task) if red_train?
      build_failed
    end

    def build_failed
      aborting_tasks(true, PredictiveBranch::PIPELINE_TASKS_FAILED)
      failed
    end

    # The CI comment can then name no job, so the log keeps the output that shows why.
    def log_failure_without_job_status(task)
      return unless task && stopped_without_code_failure?

      tail = task.chunk_output.to_s.lines.last(FAILED_TASK_LOG_LINES).join
      Rails.logger.warn("Predictive build #{id}: #{task.predictive_task_type} task #{task.id} ended " \
                        "#{task.status} with no failed job status. Last output lines:\n#{tail}")
    end

    def cleanup_abort_tasks
      predictive_build_tasks
    end

    def cleanup_abort_stack
      predictive_branches.first.stack
    end

    # The run step triggers its Jenkins jobs one by one. The abort step aborts only the jobs that
    # already run, so the run step must stop first, or it starts the rest after the abort.
    def abort_run_tasks
      predictive_build_tasks.where(predictive_task_type: 'run', status: Task::ACTIVE_STATUSES).each do |task|
        task.abort!(aborted_by: Shipit::CommandLineUser.new)
      end
    end

    def aborting_tasks(is_failed, reject_reason)
      Rails.logger.info("Predictive build #{id} aborting_tasks; predictive build data: #{self.to_json}; backtrace: [#{Thread.current.backtrace.join(";")}]")
      # An abort task that fails counts as a CI failure and rejects the merge requests that still
      # wait, so the ones that stay in the queue are released before the first abort task runs.
      rejected, released = predictive_branches.partition do |p_branch|
        is_failed && (ci_pipeline_failed? || p_branch.failed?)
      end
      released.each { |p_branch| p_branch.cancel_predictive_merge_requests(reject_reason) }

      if ci_pipeline_tasks_running?
        ci_pipeline_canceling
        abort_run_tasks
        trigger_pipeline_tasks(true) if predictive_branches.any?
      end

      predictive_branches.each do |p_branch|
        if ci_stack_tasks_running? && p_branch.tasks_in_progress? && !p_branch.tasks_canceling?
          p_branch.tasks_canceling
          p_branch.abort_run_tasks
          p_branch.trigger_task(true)
        end
      end

      rejected.each { |p_branch| p_branch.reject_predictive_merge_requests(reject_reason) }
    end

    # Merge requests this build still tests that are no longer pending: canceled in the UI
    # or the API, or canceled by MergeQueueHandler on a close or a push.
    def merge_requests_left_queue
      waiting_predictive_merge_requests.map(&:merge_request).reject(&:pending?).uniq
    end

    # A predictive merge request that was canceled or rejected while the build kept running.
    def predictive_merge_requests_stopped?
      PredictiveMergeRequest.where(predictive_branch: predictive_branches, status: %w(canceled rejected)).any?
    end

    # The predictive branches already contain the commits of these merge requests, so
    # nothing in this build can merge. The other merge requests stay pending and run in the
    # next build.
    def stop_for_merge_requests_left_queue(merge_requests, refresh: true)
      waiting_predictive_merge_requests.where(merge_request: merge_requests).each do |pmr|
        pmr.cancel(pmr.predictive_branch.comment_msg(left_queue_reason(pmr, refresh: refresh)))
      end
      cancel
      aborting_tasks(false, PredictiveBranch::CANCELED_DUE_TO_LEFT_QUEUE)
    end

    # No CI task reported a failure: the status check lost the build, a task was lost (eviction,
    # restart) or the verify polls failed. A failure in the tested code always marks a task failed.
    def stopped_without_code_failure?
      (ci_jobs_statuses + predictive_branches.flat_map(&:ci_jobs_statuses)).none?(&:failed?)
    end

    def target_branch_moved?
      predictive_branches.any?(&:target_branch_moved?)
    end

    # The gate tested the old base, so nothing in this build can merge. The merge requests
    # stay pending with their request time, so the next build takes them first.
    def stop_for_target_branch_moved
      cancel
      aborting_tasks(false, PredictiveBranch::TARGET_BRANCH_MOVED)
    end

    def build_message
      if status.in?(WIP_STATUSES)
        minutes = ((Time.now - created_at) / 60).to_i
        return "Your PR is next in line, shipit is currently busy processing CI #{id} which started #{minutes} minutes ago."
      else completed?
        minutes = ((updated_at - created_at) / 60).to_i
        return "CI #{id} took #{minutes} minutes to complete."
      end
      return ''
    end

    def set_ci_comments
      comment = []
      comment << "**CI #{id} is now in progress for #{pipeline.environment}**"
      comment << ""
      predictive_branches.each do |predictive_branch|
        key = predictive_branch.stack.repository.full_name
        comment << "**#{key}**"
        predictive_branch.predictive_merge_requests.each do |predictive_merge_request|
          link = "/#{key}/pull/#{predictive_merge_request.merge_request.number}"
          comment << '* [' + link + '](' + link + ')'
        end
        comment << ""
      end
      msg = <<~MSG
        #{comment.join("\n")}
      MSG
      predictive_branches.each do |p_branch|
        p_branch.set_comment_to_related_merge_requests(msg)
      end
    end

    def trigger_tasks(run_now = false)
      build_failed unless predictive_branches.any?
      # TODO: removing ci_pipeline_completed in all cases and do it just in case of emergency
      ci_pipeline_completed if in_emergency_mode? # In case of emergency, we are skipping pipeline tasks
      # ci_pipeline_completed # TODO: disabling automation tasks - to remove later
      
      if in_emergency_mode?
        predictive_branches.each do |p_branch|
          p_branch.completed
        end
        ci_stack_completed
      else
        trigger_pipeline_tasks(run_now) unless ci_pipeline_completed?
        trigger_stack_tasks(run_now)
      end
    end

    def trigger_pipeline_tasks(run_now = false)
      replay_lost_run_report(predictive_build_tasks) if ci_pipeline_running?
      predictive_task_type = new_pipeline_task_type
      return unless predictive_task_type
      stack = predictive_branches.first.stack
      user = Shipit::CommandLineUser.new
      predictive_build_task = with_lock do
        task = predictive_build_tasks.build(
          user_id: user.id,
          stack_id: stack.id,
          predictive_task_type: predictive_task_type,
          allow_concurrency: true
        )
        task.save!
        task
      end
      update_status(predictive_build_task)
      run_now ? predictive_build_task.run_now! : predictive_build_task.enqueue
      predictive_build_task
    end

    def trigger_stack_tasks(run_now = false)
      p_branches = { running: [], stopped: [], completed: [] }
      predictive_branches.each do |p_branch|
        if !p_branch.completed? && !p_branch.has_ci_tasks?
          p_branch.completed
        end
        if p_branch.tasks_in_progress?
          p_branch.trigger_task(run_now)
          p_branches[:running] << p_branch
        elsif p_branch.branch_failed?
          p_branches[:stopped] << p_branch
        elsif p_branch.completed?
          p_branches[:completed] << p_branch
        end
      end

      if p_branches[:running].size + p_branches[:completed].size != predictive_branches.size
        ci_stack_failed
        aborting_tasks(false, PredictiveBranch::STACK_TASKS_FAILED)
      elsif p_branches[:completed].any? && p_branches[:completed].size == predictive_branches.size
        ci_stack_completed
      else
        ci_stack_running
      end
    end

    private

    def waiting_predictive_merge_requests
      PredictiveMergeRequest.waiting.where(predictive_branch: predictive_branches)
    end

    def left_queue_reason(pmr, refresh: true)
      merge_request = pmr.merge_request
      begin
        merge_request.refresh! if refresh
      rescue StandardError => e
        Rails.logger.warn("Predictive build #{id}: could not refresh merge request #{merge_request.id}: #{e.message}")
      end
      return PredictiveBranch::MR_CLOSED if merge_request.closed?
      return PredictiveBranch::MR_NEW_COMMITS if merge_request.head_id != pmr.head_id
      PredictiveBranch::MR_LEFT_QUEUE
    end
  end
end
