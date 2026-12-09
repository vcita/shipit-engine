# frozen_string_literal: true

module Shipit
  class PredictiveBranch < Record
    include VerifyPollStrikes
    include LostTaskReport
    include CleanupAbort
    belongs_to :predictive_build
    belongs_to :stack
    has_many :predictive_branch_tasks
    has_many :predictive_merge_requests
    has_many :ci_jobs_statuses
    belongs_to :stack_commit, class_name: 'Shipit::Commit'

    STACK_TASKS_FAILED = 'stack_tasks_failed'
    PIPELINE_TASKS_FAILED = 'pipeline_tasks_failed'
    PREDICTIVE_BRANCH_CREATION_MERGE_FAILED = 'predictive_branch_creation_merge_failed'
    COMMIT_VALIDATION_FAILED = 'commit_validation_failed'
    MERGE_PREDICTIVE_TO_STACK_FAILED = 'merge_predictive_to_stack_failed'
    MERGE_MR_TO_PREDICTIVE_FAILED = 'merge_mr_to_predictive_failed'
    MR_MERGED_TO_PREDICTIVE = 'mr_merged_to_predictive'
    CANCELED_DUE_TO_EMERGENCY = 'canceled_due_to_emergency'
    MR_STOPPED = 'mr_stopped'
    MR_LEFT_QUEUE = 'mr_left_queue'
    MR_CLOSED = 'mr_closed'
    MR_NEW_COMMITS = 'mr_new_commits'
    CANCELED_DUE_TO_LEFT_QUEUE = 'canceled_due_to_left_queue'
    TARGET_BRANCH_MOVED = 'target_branch_moved'
    MR_LEFT_QUEUE_DURING_MERGE = 'mr_left_queue_during_merge'

    REJECTION_OPTIONS = %w(stack_tasks_failed pipeline_tasks_failed merged_failed).freeze
    WAITING_STATUSES = %w(pending).freeze
    WIP_STATUSES = %w(pending tasks_running tasks_verification).freeze

    state_machine :status, initial: :pending do
      state :pending
      state :tasks_running
      state :tasks_verification
      state :tasks_verifying
      state :tasks_canceling
      state :tasks_canceled
      state :failed
      state :completed

      event :tasks_running do
        transition any => :tasks_running
      end

      event :tasks_verification do
        transition any => :tasks_verification
      end

      event :tasks_verifying do
        transition any => :tasks_verifying
      end

      event :tasks_canceling do
        transition any => :tasks_canceling
      end

      event :tasks_canceled do
        transition any => :tasks_canceled
      end

      event :completed do
        transition any => :completed
      end

      event :failed do
        transition any => :failed
      end

      after_transition any => %i(tasks_canceled failed completed) do |predictive_branch|
        predictive_branch.set_metrics
      end
    end

    def set_metrics
      labels = {pipeline: predictive_build.pipeline.id.to_s, stack: stack.repository.full_name, status: status.to_s}
      seconds = (updated_at - created_at).to_i
      ApplicationMetrics.increment_counter(:shipit_predictive_branch_count, labels)
      ApplicationMetrics.increment_counter(:shipit_predictive_branch_duration_seconds_sum, labels, seconds)
    rescue Exception => e
      puts "Shipit::PredictiveBranch#set_metrics - Error: #{e.message}"
    end

    def tasks_in_progress?
      pending? || tasks_running? || tasks_verification? || tasks_verifying? || tasks_canceling?
    end

    def branch_failed?
      tasks_canceled? || failed?
    end

    def new_task_type
      if pending?
        :run
      elsif tasks_verification? || tasks_verifying?
        :verify
      elsif tasks_canceling?
        :abort
      else
        false
      end
    end

    def update_status(task)
      task_status = task.status.to_sym
      predictive_task_type = task.predictive_task_type.to_sym
      # PredictiveBuild#aborting_tasks stops the run step on purpose, so its end is not a CI result.
      # The run step can start a Jenkins job after the abort step, so the abort runs again.
      if predictive_task_type == :run && (tasks_canceling? || tasks_canceled?)
        schedule_cleanup_abort if task.finished?
        return
      end
      return cleanup_abort_ended(task) if cleanup_abort?(task)

      status, jobs, no_match_message = Shipit::PredictiveBuild.parse_task_output(task)
      upsert_ci_job_statuses(jobs) unless predictive_task_type == :run

      ci_tasks_cache_key = "PredictiveBranch::update_status_#{id}"
      if no_match_message
        Shipit.redis.incr(ci_tasks_cache_key)
        task_status = :failed if Shipit.redis.get(ci_tasks_cache_key).to_i > 3
      else
        Shipit.redis.del(ci_tasks_cache_key) if Shipit.redis.get(ci_tasks_cache_key).present?
      end

      unless [:success, :pending, :running].include? task_status
        return run_task_failed(task) if predictive_task_type == :run
        schedule_cleanup_abort if predictive_task_type == :abort
        # Only a LOST poll (reaped as zombie => :error, hung => :timedout) is
        # tolerated with strikes — it says nothing about the CI itself and the
        # next cron tick re-polls anyway. A :failed poll is the script exiting
        # non-zero on a real CI failure and must fail the run immediately.
        if predictive_task_type == :verify && [:error, :timedout].include?(task_status)
          return task_failed if verify_poll_strike! > MAX_VERIFY_POLL_STRIKES
          Rails.logger.warn("Predictive branch #{id}: verify task #{task.id} ended #{task_status}, keeping status and waiting for next poll")
          return
        end
        return task_failed
      end
      # Only a completed successful poll proves the CI is healthy; a freshly
      # created (:pending) task must not reset the consecutive-failure count.
      clear_verify_poll_strikes if predictive_task_type == :verify && task_status == :success


      if predictive_task_type == :run
        tasks_running       if task_status == :running || task_status == :pending
        tasks_verification  if task_status == :success
      elsif predictive_task_type == :verify
        tasks_verifying     if task_status == :running || task_status == :pending || status == :running
        completed           if task_status == :success && status == :success
        task_failed         if task_status == :success && status == :aborted
      elsif predictive_task_type == :abort
        tasks_canceling     if task_status == :running || task_status == :pending
        tasks_canceled      if task_status == :success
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
          begin
            Shipit::CiJobsStatus.create!(predictive_branch_id: self.id,
                                         name: params[:job_name],
                                         status: CiJobsStatus.status_for(params[:status]),
                                         link: params[:link])
          rescue Exception => e
            puts "--------- upsert_ci_job_statuses:: failed to create CiJobsStatus. Error: #{e.message}"
            puts "--------- upsert_ci_job_statuses:: predictive_branch_id: #{self.id} ; name: #{params[:job_name]} ; status: #{params[:status]} link: #{params[:link]}"
          end

        end
      end
    end

    def has_ci_tasks?
      stack.cached_deploy_spec.present? && stack.cached_deploy_spec.config.present? &&
        stack.cached_deploy_spec.config['ci'].present? && stack.cached_deploy_spec.config['ci']['stack'].present? &&
        stack.cached_deploy_spec.config['ci']['stack'].size == 3
    rescue Exception => e
      puts "Shipit::PredictiveBranch#has_ci_tasks? - Error: #{e.message}"
      return false
    end

    def cleanup_abort_tasks
      predictive_branch_tasks
    end

    def cleanup_abort_stack
      stack
    end

    # See PredictiveBuild#abort_run_tasks.
    def abort_run_tasks
      predictive_branch_tasks.where(predictive_task_type: 'run', status: Task::ACTIVE_STATUSES).each do |task|
        task.abort!(aborted_by: Shipit::CommandLineUser.new)
      end
    end

    def trigger_task(run_now = false)
      replay_lost_run_report(predictive_branch_tasks) if tasks_running?
      predictive_task_type = new_task_type
      return unless predictive_task_type
      user = Shipit::CommandLineUser.new
      predictive_branch_task = with_lock do
        task = predictive_branch_tasks.build(
          user_id: user.id,
          stack_id: stack.id,
          predictive_task_type: predictive_task_type,
          allow_concurrency: true
        )
        task.save!
        task
      end
      update_status(predictive_branch_task)
      run_now ? predictive_branch_task.run_now! : predictive_branch_task.enqueue
      predictive_branch_task
    end

    def task_failed
      failed
      return if resolve_red_train

      reject_predictive_merge_requests(STACK_TASKS_FAILED)
    end

    def run_task_failed(task)
      msg = STACK_TASKS_FAILED
      task.chunks.each do |chunk|
        msg = PREDICTIVE_BRANCH_CREATION_MERGE_FAILED if chunk.text.include?('terminated with exit status 128')
      end

      failed
      return if resolve_red_train

      reject_predictive_merge_requests(msg)
    end

    def resolve_red_train
      predictive_build.train? && RedTrain.new(predictive_build).resolve_stack_failure(self)
    end

    def cancel_predictive_merge_requests(reject_reason = nil)
      Rails.logger.info("Predictive branch #{id} canceling predictive merge requests with reason #{reject_reason}; predictive branch data: #{self.to_json}; backtrace: [#{Thread.current.backtrace.join(";")}]")
      predictive_merge_requests.waiting.each do |pmr|
        pmr.cancel(comment_msg(reject_reason))
      end
    end

    def reject_predictive_merge_requests(reject_reason)
      Rails.logger.info("Predictive branch #{id} rejecting predictive merge requests with reason #{reject_reason}; predictive branch data: #{self.to_json}; backtrace: [#{Thread.current.backtrace.join(";")}]˝")
      keep_place = reject_reason.in?([STACK_TASKS_FAILED, PIPELINE_TASKS_FAILED]) &&
                   predictive_build.stopped_without_code_failure?
      predictive_merge_requests.waiting.each do |pmr|
        msg = comment_msg(reject_reason)
        if keep_place
          ([pmr.merge_request] + pmr.merge_request.with_merge_requests).each(&:keep_queue_place!)
          msg = "#{msg}\n#{KEPT_QUEUE_PLACE_MSG}"
        end
        pmr.reject(msg)
      end
      # delete_closed_branch(stack.github_repo_name, branch)
    end

    KEPT_QUEUE_PLACE_MSG = "Shipit read no failed job for this CI, so the pull request keeps its place in the " \
                           "queue. Comment `/shipit` to run it again."

    def additional_failed_information
      return failed_branch_information if failed?
      failed_branches = []
      predictive_build.predictive_branches.each do |p_build_branch|
        failed_branches << p_build_branch if p_build_branch.failed?
      end
      return stopped_ci_information if failed_branches.empty?

      res = []
      res << "We had to start over, we failed to process your request due to CI failures of the following projects: "
      failed_branches.each do |fb|
        name = fb.stack.repository.full_name
        res << "**#{name}**"
        fb.predictive_merge_requests.each do |pmr|
          res << "* /#{name}/pull/#{pmr.merge_request.number}"
        end
      end
      res
    end

    TROUBLESHOOTING_LINK = "[Shipit troubleshooting](https://myvcita.atlassian.net/wiki/spaces/IT/pages/2174976098/" \
                           "Shipit+Troubleshooting+Guide#Failed-due-to-CI-failures)"

    # The checks of this branch failed. With no failed job, reject_predictive_merge_requests adds that the pull
    # request keeps its queue place, so this message gives no next step then.
    def failed_branch_information
      prs = predictive_build.predictive_branches.flat_map do |p_branch|
        repo = p_branch.stack.repository.full_name
        p_branch.predictive_merge_requests.map { |pmr| "#{repo}##{pmr.merge_request.number}" }
      end
      stopped = stopping_jobs
      res = if prs.size > 1
        ["CI #{predictive_build.id} failed. It tested #{prs.size} pull requests together: #{prs.join(', ')}."]
      else
        ["CI #{predictive_build.id} failed. It tested only this pull request, " \
         "so no other pull request caused the failure."]
      end
      if stopped.empty?
        res << "Shipit read no failed check. See the GitHub checks below."
      else
        res << "Failed checks:"
        stopped.each { |job| res << "* #{job.name} (#{job.status}) - [#{job.link}](#{job.link})" }
        res << "An aborted check often ran past its time limit in Jenkins." if stopped.none?(&:failed?)
      end
      res << ""
      if stopped.any?(&:failed?)
        res << if prs.size > 1
          "If the failure does not come from your change, comment `/shipit single` to test this pull request alone."
        else
          "Fix the failure, then comment `/shipit`."
        end
      end
      res << TROUBLESHOOTING_LINK
      res.join("\n")
    end

    def ci_jobs
      predictive_build.ci_jobs_statuses + predictive_build.predictive_branches.flat_map(&:ci_jobs_statuses)
    end

    # A failed job aborts the other jobs, so the aborted jobs count only when no job failed.
    def stopping_jobs(jobs = ci_jobs)
      jobs.select(&:failed?).presence || jobs.select(&:aborted?)
    end

    # The jobs that stopped the CI when no branch failed: a pipeline job in most cases.
    def stopped_ci_information
      jobs = ci_jobs
      stopped = stopping_jobs(jobs)
      if stopped.empty?
        # The verify step failed without a status line that Shipit can read (Jenkins API error, no matching
        # build), so a job of this CI can still have failed.
        res = ["CI #{predictive_build.id} stopped, and Shipit could not read which job failed."]
        if jobs.any?
          res << "Check the jobs of this CI:"
          jobs.each { |job| res << "* #{job.name} (#{job.status}) - [#{job.link}](#{job.link})" }
        else
          res << "Check the Jenkins jobs of branch `#{branch}`."
        end
        return res.join("\n")
      end

      res = ["CI #{predictive_build.id} stopped because of the following tasks:"]
      stopped.each { |job| res << "* #{job.name} (#{job.status}) - [#{job.link}](#{job.link})" }
      res << ""
      res << "Comment `/shipit` to start over."
      res.join("\n")
    end

    def comment_msg(step)
      case step
      when PIPELINE_TASKS_FAILED, STACK_TASKS_FAILED
        msg = additional_failed_information
      when COMMIT_VALIDATION_FAILED
        msg = "Someone pushed changes directly to #{stack.branch} branch, we had to stop what we're doing, please try again later."
      when MERGE_PREDICTIVE_TO_STACK_FAILED
        msg = "Failed to merge predictive branch to #{stack.branch}"
      when MERGE_MR_TO_PREDICTIVE_FAILED
        msg = "Failed to merge pull request to predictive branch"
      when PREDICTIVE_BRANCH_CREATION_MERGE_FAILED
        msg = "Failed to process your request due to merge conflicts with other PRs / branch #{stack.branch} in this CI cycle.\nShipit will re-try in case and the current cycle will fail. Please check again later."
      when MR_MERGED_TO_PREDICTIVE
        msg = "Pull request merged to branch #{stack.branch}.\n#{predictive_build.build_message}"
      when CANCELED_DUE_TO_EMERGENCY
        msg = "Pull request build attempt was canceled as part of branch '#{branch}' due to emergency build."
      when MR_STOPPED
        msg = "The pipeline process was stopped"
      when MR_LEFT_QUEUE
        msg = "This pull request left the merge queue, so Shipit stopped CI #{predictive_build.id}. " \
              "Comment `/shipit` to add it again."
      when MR_CLOSED
        msg = "This pull request was closed, so Shipit stopped CI #{predictive_build.id} " \
              "and removed it from the merge queue."
      when MR_NEW_COMMITS
        msg = "New commits were pushed while CI #{predictive_build.id} tested this pull request, " \
              "so Shipit stopped that CI and removed the pull request from the merge queue. " \
              "Comment `/shipit` to test the new commits."
      when CANCELED_DUE_TO_LEFT_QUEUE
        msg = "Shipit stopped CI #{predictive_build.id} because another pull request in it left the merge queue. " \
              "This pull request stays in the queue and runs in the next CI."
      when TARGET_BRANCH_MOVED
        msg = "New commits landed on #{stack.branch} while CI #{predictive_build.id} ran, so Shipit stopped that CI. " \
              "This pull request stays at the head of the merge queue and runs again on the new #{stack.branch}. " \
              "You do not need to comment `/shipit` again."
      when MR_LEFT_QUEUE_DURING_MERGE
        msg = "This pull request left the merge queue while Shipit merged CI #{predictive_build.id}. " \
              "Shipit had already pushed the commits that the CI tested to #{stack.branch}. " \
              "Commits pushed after that are not merged. Comment `/shipit` to merge them."
      else
        return false
      end
      <<~MSG
        #{msg}
      MSG
    end

    def update_completed_requests(merged = predictive_merge_requests.waiting)
      merged.each do |pmr|
        # delete_closed_branch(pmr.merge_request.stack.github_repo_name, pmr.merge_request.branch)
        # A cancel does not take the pipeline lock, so it can come after the last check, during the push.
        if pmr.merge_request.can_complete?
          pmr.merge_request.complete!
          pmr.merge(comment_msg(MR_MERGED_TO_PREDICTIVE))
        else
          pmr.merge(comment_msg(MR_LEFT_QUEUE_DURING_MERGE))
        end
      end
      # delete_closed_branch(stack.github_repo_name, branch)
    end

    def delete_closed_branch(repo_name, branch_name)
      begin
        if Shipit.github.api.pull_requests(repo_name, base: branch_name).empty?
          Shipit.github.api.delete_branch(repo_name, branch_name)
        end
      rescue Exception => e
        Rails.logger.error "Can't delete branch. message: #{e.message}"
      end
    end

    # The stack branch has commits that this predictive branch does not have, for example a
    # merge with the GitHub merge button during the CI. Uses git, not the commits table,
    # because that table can lag behind GitHub.
    def target_branch_moved?
      Shipit.github.api.compare(stack.github_repo_name, stack.branch, branch).behind_by.to_i > 0
    rescue Octokit::Error, Faraday::Error => e
      Rails.logger.warn("Predictive branch #{id}: could not compare #{branch} with #{stack.branch}: #{e.message}")
      false
    end

    def set_comment_to_related_merge_requests(msg)
      predictive_merge_requests.each do |pmr|
        pmr.add_comment(msg)
      end
    end
  end
end
