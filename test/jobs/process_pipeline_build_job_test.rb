# frozen_string_literal: true
require 'test_helper'

module Shipit
  class ProcessPipelineBuildJobTest < ActiveSupport::TestCase
    setup do
      @stack = shipit_stacks(:shipit)
      @pipeline = Pipeline.create!(name: 'shipit-test', environment: 'production')
      @stack.update_column(:pipeline_id, @pipeline.id)

      @first = shipit_merge_requests(:shipit_pending)
      @second = shipit_merge_requests(:shipit_pending_unmergeable)

      @build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-1')
      @build.tasks_running
      @branch = PredictiveBranch.create!(
        predictive_build: @build,
        branch: @build.branch,
        stack: @stack,
        stack_commit: shipit_commits(:fifth),
      )
      @first_pmr = PredictiveMergeRequest.create!(merge_request: @first, predictive_branch: @branch, head: @first.head)
      @second_pmr = PredictiveMergeRequest.create!(merge_request: @second, predictive_branch: @branch, head: @second.head)

      @job = ProcessPipelineBuildJob.new
      MergeRequest.any_instance.stubs(:refresh!)
      MergeRequest.any_instance.stubs(:set_comment)
      PredictiveBranch.any_instance.stubs(:trigger_task)
      PredictiveBranch.any_instance.stubs(:target_branch_moved?).returns(false)
    end

    test "#perform stops the build when a pull request in it is canceled" do
      @first.cancel!
      PredictiveBuild.any_instance.expects(:trigger_pipeline_tasks).with(true)

      @job.perform(@pipeline)

      assert_predicate @build.reload, :canceled?
      assert_predicate @build, :ci_pipeline_canceling?
      assert_predicate @branch.reload, :tasks_canceling?
      assert_predicate @first_pmr.reload, :canceled?
      assert_predicate @first.reload, :canceled?
    end

    test "#perform stops the CI run step, so it starts no more Jenkins jobs after the stop" do
      run_task = @branch.predictive_branch_tasks.create!(
        stack: @stack, predictive_task_type: 'run', allow_concurrency: true, status: 'running'
      )
      run_task.ping
      @first.cancel!
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)

      @job.perform(@pipeline)

      assert_predicate run_task.reload, :aborting?
      aborts = []
      run_task.should_abort? { |count| aborts << count }
      assert_equal [1], aborts
    end

    test "#perform puts the other pull requests of the stopped build back in the queue" do
      original_requested_at = @second.merge_requested_at
      @first.cancel!
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)

      @job.perform(@pipeline)

      assert_predicate @second_pmr.reload, :canceled?
      assert_predicate @second.reload, :pending?
      assert_equal original_requested_at, @second.merge_requested_at
    end

    test "#perform tells each pull request why the build stopped" do
      @first.cancel!
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/left the merge queue/)).once
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/another pull request in it left/)).once

      @job.perform(@pipeline)
    end

    test "#perform names new commits as the reason when the head changed" do
      @first.update!(head: shipit_commits(:first))
      @first.cancel!
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/New commits were pushed/)).once
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/another pull request in it left/)).once

      @job.perform(@pipeline)
    end

    test "#perform names the close as the reason for a closed pull request" do
      @first.update!(state: 'closed')
      @first.cancel!
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/was closed/)).once
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/another pull request in it left/)).once

      @job.perform(@pipeline)
    end

    test "#perform does not merge a single build while a ticket check of its pull request runs" do
      single_build_with_ticket('tasks_completed', 'pending')
      @job.expects(:merging_process).never

      @job.perform(@pipeline)

      assert_equal 'tasks_completed', @build.reload.status
      assert_predicate @second.reload, :pending?
    end

    test "#perform merges a single build when the tickets of its pull requests are green" do
      single_build_with_ticket('tasks_completed', 'success')
      @job.expects(:merging_process).with(@build)

      @job.perform(@pipeline)
    end

    test "#perform stops a single build when a ticket check of its pull request fails" do
      single_build_with_ticket('tasks_running', 'failure')
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)

      @job.perform(@pipeline)

      assert_predicate @build.reload, :canceled?
      assert_predicate @branch.reload, :tasks_canceling?
      assert_equal 'ticket_failed', @first.reload.rejection_reason
      assert_equal 'ticket_failed', @second.reload.rejection_reason
    end

    test "#perform does not merge a train of one pull request while a ticket check runs" do
      single_build_with_ticket('tasks_completed', 'pending')
      @build.update_column(:mode, Pipeline::MERGE_MODE_TRAIN)
      @second_pmr.destroy
      @job.expects(:merging_process).never

      @job.perform(@pipeline)

      assert_equal 'tasks_completed', @build.reload.status
    end

    test "#perform stops a train of one pull request when a ticket check fails" do
      single_build_with_ticket('tasks_running', 'failure')
      @build.update_column(:mode, Pipeline::MERGE_MODE_TRAIN)
      @second_pmr.destroy
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)

      @job.perform(@pipeline)

      assert_predicate @build.reload, :canceled?
      assert_equal 'ticket_failed', @first.reload.rejection_reason
      assert_predicate @second.reload, :pending?
    end

    test "#perform does not merge a train of one root and its linked pull request while a ticket check runs" do
      single_build_with_ticket('tasks_completed', 'pending')
      @build.update_column(:mode, Pipeline::MERGE_MODE_TRAIN)
      @second.update_column(:merge_request_id, @first.id)
      @job.expects(:merging_process).never

      @job.perform(@pipeline)

      assert_equal 'tasks_completed', @build.reload.status
    end

    test "#perform asks for no ticket while a train build runs" do
      single_build_with_ticket('tasks_completed', 'pending')
      @build.update_column(:mode, Pipeline::MERGE_MODE_TRAIN)
      Pipeline.any_instance.expects(:ticket_before_merge?).never
      @job.expects(:merging_process).with(@build)

      @job.perform(@pipeline)
    end

    test "#perform keeps the build when every pull request is still queued" do
      @job.expects(:run_tasks).with(@build)

      @job.perform(@pipeline)

      assert_predicate @build.reload, :tasks_running?
      assert_predicate @first_pmr.reload, :pending?
    end

    test "#perform stops the build when the target branch moved and keeps its pull requests first in the queue" do
      PredictiveBranch.any_instance.stubs(:target_branch_moved?).returns(true)
      PredictiveBuild.any_instance.expects(:trigger_pipeline_tasks).with(true)
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/New commits landed on master/)).twice
      requested_at = [@first.merge_requested_at, @second.merge_requested_at]

      @job.perform(@pipeline)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first_pmr.reload, :canceled?
      assert_predicate @second_pmr.reload, :canceled?
      assert_predicate @first.reload, :pending?
      assert_predicate @second.reload, :pending?
      assert_equal requested_at, [@first.merge_requested_at, @second.merge_requested_at]
    end

    test "#commits_validation names a push to the pull request, not a push to the target branch" do
      @build.tasks_completed
      @first.update!(head: shipit_commits(:first))
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/New commits were pushed/)).once
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/another pull request in it left/)).once

      @job.commits_validation(@build)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first.reload, :canceled?
      assert_predicate @second.reload, :pending?
    end

    test "#merge_build puts the pull requests back in the queue when the fast-forward fails on a moved target" do
      @build.waiting_for_merging
      build = @build
      @job.define_singleton_method(:merge_predictive_branches) do |_predictive_build, _dir|
        build.merging_failed
        {}
      end
      PredictiveBuild.any_instance.stubs(:target_branch_moved?).returns(true)
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      @job.expects(:push_build).never

      @job.merge_build(@build)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first_pmr.reload, :canceled?
      assert_predicate @first.reload, :pending?
      assert_predicate @second.reload, :pending?
    end

    test "#merge_predictive_branches keeps the predictive branch on GitHub for the check before the push" do
      @build.waiting_for_merging
      commands = stub(git_clone: stub(run!: true), git_fetch: stub(run!: true), git_merge_ff: stub(run!: true))
      commands.expects(:git_delete_branch).never
      Commands.stubs(:for).returns(commands)

      @job.merge_predictive_branches(@build, Dir.tmpdir)

      assert_predicate @build.reload, :waiting_for_merging?
    end

    test "#push_build pushes with a lease, then deletes the predictive branch" do
      @build.waiting_for_merging
      commands = mock
      order = sequence('push')
      commands.expects(:git_pull_request_merges).returns(stub(run!: "#{'a' * 40}\n")).in_sequence(order)
      commands.expects(:git_push_to_target).returns(stub(run!: true)).in_sequence(order)
      commands.expects(:git_last_commit).returns(stub(run!: +"#{shipit_commits(:fifth).sha}\r\n")).in_sequence(order)
      commands.expects(:git_delete_branch).with(@branch.branch).returns(stub(run!: true)).in_sequence(order)

      pushed = @job.push_build(@build, { @stack => commands })

      assert_equal [@branch], pushed
      assert_predicate @build.reload, :waiting_for_merging?
    end

    test "#push_build pushes the pull requests of a train one merge commit at a time" do
      @build.waiting_for_merging
      base = 'b' * 40
      first_merge = 'c' * 40
      second_merge = 'd' * 40
      commands = mock
      order = sequence('push')
      merges = stub(run!: "#{first_merge}\n#{second_merge}\n")
      commands.expects(:git_pull_request_merges).returns(merges).in_sequence(order)
      commands.expects(:git_last_commit).with(@stack.branch).returns(stub(run!: "#{base}\n")).in_sequence(order)
      commands.expects(:git_push_commit_to_target).with(first_merge, base).returns(stub(run!: true)).in_sequence(order)
      commands.expects(:git_push_commit_to_target).with(second_merge, first_merge)
        .returns(stub(run!: true)).in_sequence(order)
      commands.expects(:git_last_commit).returns(stub(run!: +"#{shipit_commits(:fifth).sha}\r\n")).in_sequence(order)
      commands.expects(:git_delete_branch).with(@branch.branch).returns(stub(run!: true)).in_sequence(order)
      commands.expects(:git_push_to_target).never

      assert_equal [@branch], @job.push_build(@build, { @stack => commands })
      assert_predicate @build.reload, :waiting_for_merging?
    end

    test "#push_build tries the push of a later merge of a train again" do
      @build.waiting_for_merging
      @job.expects(:sleep).with(ProcessPipelineBuildJob::PUSH_RETRY_WAIT).once
      Rails.logger.stubs(:warn)
      Rails.logger.expects(:warn).with(all_of(includes('d' * 40), includes('GH006'))).once
      commands = train_commands('c' * 40, 'd' * 40)
      commands.expects(:git_push_commit_to_target).with('c' * 40, 'b' * 40).returns(stub(run!: true)).once
      commands.expects(:git_push_commit_to_target).with('d' * 40, 'c' * 40)
        .returns(refused_push).then.returns(stub(run!: true)).twice

      assert_equal [@branch], @job.push_build(@build, { @stack => commands })
      assert_predicate @build.reload, :waiting_for_merging?
    end

    test "#push_build does not try the push of the first merge of a train again" do
      @build.waiting_for_merging
      @job.expects(:sleep).never
      Rails.logger.stubs(:error)
      commands = train_commands('c' * 40, 'd' * 40)
      commands.expects(:git_push_commit_to_target).with('c' * 40, 'b' * 40).returns(refused_push).once

      assert_empty @job.push_build(@build, { @stack => commands })

      assert_predicate @build.reload, :merging_failed?
      assert_predicate @first_pmr.reload, :pending?
    end

    test "#push_build marks the pushed pull requests merged when a later merge of the train is refused" do
      @build.waiting_for_merging
      @job.stubs(:sleep)
      Rails.logger.stubs(:error)
      commands = train_commands('c' * 40, 'd' * 40)
      commands.expects(:git_push_commit_to_target).with('c' * 40, 'b' * 40).returns(stub(run!: true)).once
      commands.expects(:git_push_commit_to_target).with('d' * 40, 'c' * 40)
        .returns(refused_push).times(ProcessPipelineBuildJob::PUSH_ATTEMPTS)
      comments = []
      MergeRequest.any_instance.stubs(:set_comment).with { |comment| comments << comment }

      assert_empty @job.push_build(@build, { @stack => commands })

      assert_equal 1, comments.size
      assert_includes comments.first, "Pull request merged to branch #{@stack.branch}"
      refute_includes comments.first, 'next in line'

      assert_predicate @build.reload, :merging_failed?
      assert_predicate @first_pmr.reload, :merged?
      assert_predicate @second_pmr.reload, :pending?
    end

    test "#merge_build puts the pull requests back in the queue when the lease rejects the push" do
      @build.waiting_for_merging
      commands = mock
      commands.stubs(:git_pull_request_merges).returns(stub(run!: "#{'a' * 40}\n"))
      commands.expects(:git_push_to_target).returns(stub.tap { |s| s.stubs(:run!).raises(Command::Failed.new('stale info', 1)) })
      commands.expects(:git_delete_branch).never
      stack = @stack
      @job.define_singleton_method(:merge_predictive_branches) { |_predictive_build, _dir| { stack => commands } }
      # The target moves between the check before the push and the push itself.
      PredictiveBuild.any_instance.stubs(:target_branch_moved?).returns(false).then.returns(true)
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)

      @job.merge_build(@build)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first.reload, :pending?
      assert_predicate @second.reload, :pending?
    end

    test "#push_build logs the git output when the push fails" do
      @build.waiting_for_merging
      error = Command::Failed.new('git push terminated with exit status 1', 1)
      error.output = "remote: error: GH006: Protected branch update failed for refs/heads/master.\n"
      commands = mock
      commands.stubs(:git_pull_request_merges).returns(stub(run!: "#{'a' * 40}\n"))
      commands.expects(:git_push_to_target).returns(stub.tap { |s| s.stubs(:run!).raises(error) })
      Rails.logger.stubs(:error)
      Rails.logger.expects(:error).with(includes('GH006: Protected branch update failed'))

      assert_empty @job.push_build(@build, { @stack => commands })
      assert_predicate @build.reload, :merging_failed?
    end

    test "#merge_predictive_branches logs the git output when a git command fails" do
      @build.waiting_for_merging
      error = Command::Failed.new('git merge --ff-only terminated with exit status 128', 128)
      error.output = "fatal: Not possible to fast-forward, aborting.\n"
      merge = stub.tap { |s| s.stubs(:run!).raises(error) }
      Commands.stubs(:for).returns(stub(git_clone: stub(run!: true), git_fetch: stub(run!: true), git_merge_ff: merge))
      Rails.logger.stubs(:error)
      Rails.logger.expects(:error).with(includes('Not possible to fast-forward'))

      @job.merge_predictive_branches(@build, Dir.tmpdir)

      assert_predicate @build.reload, :merging_failed?
    end

    test "#merge_build rejects the pull requests when the push fails and the target did not move" do
      @build.waiting_for_merging
      commands = mock
      commands.stubs(:git_pull_request_merges).returns(stub(run!: "#{'a' * 40}\n"))
      commands.expects(:git_push_to_target).returns(stub.tap { |s| s.stubs(:run!).raises(Command::Failed.new('denied', 1)) })
      stack = @stack
      @job.define_singleton_method(:merge_predictive_branches) { |_predictive_build, _dir| { stack => commands } }
      PredictiveBuild.any_instance.stubs(:target_branch_moved?).returns(false)

      @job.merge_build(@build)

      assert_predicate @build.reload, :merging_failed?
      assert_predicate @first.reload, :rejected?
    end

    test "#perform compares each predictive branch twice on the tick that merges" do
      @build.waiting_for_merging
      @job.stubs(:merge_predictive_branches).returns({})
      @job.stubs(:push_build).returns([@branch])
      PredictiveBranch.any_instance.expects(:target_branch_moved?).twice.returns(false)

      @job.perform(@pipeline)

      assert_predicate @build.reload, :completed?
    end

    test "#commits_validation fetches each merge request from GitHub once" do
      @build.tasks_completed
      @first.update!(head: shipit_commits(:first))
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      MergeRequest.any_instance.expects(:refresh!).twice

      @job.commits_validation(@build)

      assert_predicate @build.reload, :canceled?
    end

    test "#merge_build does not push when a pull request left the queue during the merge" do
      @build.waiting_for_merging
      first = @first
      @job.define_singleton_method(:merge_predictive_branches) do |_predictive_build, _dir|
        first.cancel!
        {}
      end
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      @job.expects(:push_build).never

      @job.merge_build(@build)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first_pmr.reload, :canceled?
      assert_predicate @first.reload, :canceled?
    end

    test "#merging_process completes the build when a pull request is canceled during the push" do
      @build.waiting_for_merging
      first = @first
      @job.stubs(:merge_predictive_branches).returns({})
      @job.define_singleton_method(:push_build) { |_predictive_build, _commands| first.cancel! }
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/left the merge queue while Shipit merged/)).once
      MergeRequest.any_instance.expects(:set_comment).with(regexp_matches(/merged to branch/)).once

      @job.merging_process(@build)

      assert_predicate @build.reload, :completed?
      assert_predicate @first.reload, :canceled?
      assert_predicate @first_pmr.reload, :merged?
      assert_predicate @second.reload, :merged?
      assert_predicate @second_pmr.reload, :merged?
    end

    test "#merging_process does not merge a build with a canceled predictive merge request" do
      @build.tasks_completed
      @second_pmr.canceled
      PredictiveBuild.any_instance.stubs(:trigger_pipeline_tasks)
      @job.expects(:merge_build).never

      @job.merging_process(@build)

      assert_predicate @build.reload, :canceled?
      assert_predicate @first.reload, :pending?
    end

    test "#create_predictive_branches rejects a pull request that does not merge and branches the others" do
      build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-2')
      ok = stub(run!: true)
      commands = stub(git_clone: ok, git_fetch: ok, git_checkout: ok, git_reset: ok, git_clean: ok)
      commands.stubs(:git_merge_origin_as_pr).with(@first.branch, @first.number)
        .returns(stub.tap { |s| s.stubs(:run!).raises(Command::Failed.new('merge conflict', 1)) })
      commands.expects(:git_merge_origin_as_pr).with(@second.branch, @second.number).once.returns(ok)
      commands.expects(:git_push).with(true).once.returns(ok)
      Commands.stubs(:for).returns(commands)

      merged = @job.create_predictive_branches(build, [@first, @second])

      assert_equal [@second], merged
      assert_predicate @first.reload, :rejected?
      assert_equal 'not_mergeable', @first.rejection_reason
      branches = build.predictive_branches.to_a
      assert_equal 1, branches.size
      assert_equal [@second], branches.first.predictive_merge_requests.map(&:merge_request)
    end

    test "#create_predictive_branches keeps a pull request of a train in the queue when it conflicts with the train" do
      build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-2')
      ok = stub(run!: true)
      commands = stub(git_clone: ok, git_fetch: ok, git_checkout: ok, git_reset: ok, git_clean: ok, git_push: ok)
      commands.stubs(:git_merge_origin_as_pr).with(@first.branch, @first.number).returns(ok)
      commands.stubs(:git_merge_origin_as_pr).with(@second.branch, @second.number)
        .returns(stub.tap { |s| s.stubs(:run!).raises(Command::Failed.new('merge conflict', 1)) })
      Commands.stubs(:for).returns(commands)
      @second.expects(:set_comment).with(regexp_matches(/stays in the merge queue/)).once

      merged = @job.create_predictive_branches(build, [@first, @second], nil, requeue_conflicts: true)

      assert_equal [@first], merged
      assert_predicate @second.reload, :pending?
      assert_equal [@first], build.predictive_branches.first.predictive_merge_requests.map(&:merge_request)
    end

    test "#create_predictive_branches rejects a pull request of a train that never merges with the train" do
      build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-2')
      ok = stub(run!: true)
      commands = stub(git_clone: ok, git_fetch: ok, git_checkout: ok, git_reset: ok, git_clean: ok, git_push: ok)
      commands.stubs(:git_merge_origin_as_pr).with(@first.branch, @first.number).returns(ok)
      commands.stubs(:git_merge_origin_as_pr).with(@second.branch, @second.number)
        .returns(stub.tap { |s| s.stubs(:run!).raises(Command::Failed.new('merge conflict', 1)) })
      Commands.stubs(:for).returns(commands)

      (MergeRequest::MAX_TRAIN_CONFLICTS + 1).times do
        @job.create_predictive_branches(build, [@first, @second], nil, requeue_conflicts: true)
      end

      assert_predicate @second.reload, :rejected?
    end

    test "#generate_predictive_build records the mode of a build that has a branch" do
      @build.cancel
      @pipeline.stubs(:build_modes).returns([Pipeline::MERGE_MODE_SINGLE])
      @pipeline.stubs(:release_candidates).with(Pipeline::MERGE_MODE_SINGLE).returns([@first])
      @job.stubs(:create_predictive_branches).with do |build, *|
        PredictiveBranch.create!(predictive_build: build, branch: build.branch, stack: @stack, stack_commit: shipit_commits(:fifth))
      end.returns([@first])

      build = @job.generate_predictive_build(@pipeline)

      assert_equal Pipeline::MERGE_MODE_SINGLE, build.reload.mode
      assert_predicate build, :branched?
    end

    test "#generate_predictive_build passes the train caps to a train" do
      Stack.any_instance.stubs(:train?).returns(true)
      @build.cancel
      @pipeline.stubs(:release_candidates).returns([])
      @pipeline.stubs(:release_candidates).with(Pipeline::MERGE_MODE_TRAIN).returns([@first, @second])
      @pipeline.expects(:train_passengers).with([@first, @second]).returns([@first])
      @job.expects(:create_predictive_branches).with(anything, [@first], nil, requeue_conflicts: true).returns([])

      build = @job.generate_predictive_build(@pipeline)

      assert_predicate build, :completed?
    end

    test "#generate_predictive_build keeps the default mode of a stack with `merge.train: false` as it was" do
      Stack.any_instance.stubs(:train?).returns(false)
      @build.cancel
      @pipeline.stubs(:release_candidates).returns([])
      @pipeline.stubs(:release_candidates).with(Pipeline::MERGE_MODE_TRAIN).returns([@first, @second])
      @pipeline.expects(:train_passengers).never
      @job.expects(:create_predictive_branches).with(anything, [@first, @second], nil, requeue_conflicts: false).returns([])

      @job.generate_predictive_build(@pipeline)
    end

    test "#generate_predictive_build leaves no pending build behind when a mode merges nothing" do
      @build.cancel
      @pipeline.stubs(:build_modes).returns(%w(promote single))
      @pipeline.stubs(:release_candidates).with('promote').returns([@first])
      @pipeline.stubs(:release_candidates).with('single').returns([@second])
      @job.stubs(:create_predictive_branches).returns([])

      @job.generate_predictive_build(@pipeline)

      assert_empty PredictiveBuild.where(pipeline: @pipeline, status: PredictiveBuild::WIP_STATUSES)
    end

    private

    # The two pull requests of the fixtures have the same head commit, so one status is the ticket of both.
    def single_build_with_ticket(status, lint_state)
      @build.update_columns(mode: Pipeline::MERGE_MODE_SINGLE, status: status)
      @stack.update!(cached_deploy_spec: DeploySpec.new('ci' => { 'ticket' => { 'lint' => 'start lint' } }))
      Commit.any_instance.stubs(:refresh_check_runs!)
      @first.head.statuses.create!(stack: @stack, context: 'lint', state: lint_state)
    end

    # The commands of a branch with pull request merges on top of the commit 'b' * 40.
    def train_commands(*merges)
      commands = mock
      commands.stubs(:git_pull_request_merges).returns(stub(run!: merges.join("\n")))
      commands.stubs(:git_last_commit).returns(stub(run!: +"#{'b' * 40}\n"))
      commands.stubs(:git_delete_branch).returns(stub(run!: true))
      commands
    end

    def refused_push
      stub.tap { |push| push.stubs(:run!).raises(Command::Failed.new('GH006', 1)) }
    end
  end
end
