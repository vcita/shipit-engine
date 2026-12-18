# frozen_string_literal: true
require 'test_helper'

module Shipit
  class PipelineTest < ActiveSupport::TestCase
    setup do
      @stack = shipit_stacks(:shipit)
      @pipeline = Pipeline.create!(name: 'shipit-test', environment: 'production')
      @stack.update_column(:pipeline_id, @pipeline.id)
      @pending = shipit_merge_requests(:shipit_pending)
      @unknown = shipit_merge_requests(:shipit_pending_not_mergeable_yet)

      Stack.any_instance.stubs(:allows_merges?).returns(true)
      MergeRequest.any_instance.stubs(:refresh!)
      MergeRequest.any_instance.stubs(:reject_unless_mergeable!).returns(false)
      MergeRequest.any_instance.stubs(:need_revalidation?).returns(false)
      Commit.any_instance.stubs(:refresh_check_runs!)
    end

    test "#remove_invalid_merge_requests keeps a pull request in the queue while GitHub computes its mergeability" do
      Shipit.github.api.expects(:add_comment).never

      valid = @pipeline.remove_invalid_merge_requests([@pending, @unknown], Pipeline::MERGE_MODE_SINGLE)

      assert_equal [@pending], valid
      assert_predicate @unknown.reload, :pending?
    end

    test "#remove_invalid_merge_requests rejects a pull request when its mergeability stays unknown too long" do
      @pipeline.remove_invalid_merge_requests([@unknown], Pipeline::MERGE_MODE_SINGLE)
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @unknown.number, regexp_matches(/not mergeable yet/))

      travel(MergeRequest::MERGEABILITY_TIMEOUT + 1.minute) do
        assert_empty @pipeline.remove_invalid_merge_requests([@unknown], Pipeline::MERGE_MODE_SINGLE)
      end

      assert_predicate @unknown.reload, :rejected?
      assert_equal 'not_mergeable', @unknown.rejection_reason
    end

    test "#waiting_for_mergeability? starts a new wait after GitHub returned a mergeability" do
      assert_predicate @unknown, :waiting_for_mergeability?

      travel(MergeRequest::MERGEABILITY_TIMEOUT + 1.minute) do
        @unknown.mergeable = true
        refute_predicate @unknown, :waiting_for_mergeability?
        @unknown.mergeable = nil
        assert_predicate @unknown, :waiting_for_mergeability?
      end
    end

    test "#release_candidates skips a pull request without a rejection while a linked pull request waits for mergeability" do
      @unknown.update_column(:merge_request_id, @pending.id)
      Shipit.github.api.expects(:add_comment).never

      candidates = @pipeline.release_candidates('default')

      assert_includes candidates, shipit_merge_requests(:shipit_pending_unmergeable)
      refute_includes candidates, @pending
      assert_predicate @pending.reload, :pending?
      assert_predicate @unknown.reload, :pending?
    end

    test "#release_candidates rejects a pull request whose linked pull request was canceled" do
      @unknown.update_columns(merge_request_id: @pending.id, merge_status: 'canceled')
      linked = "#{@stack.repository.full_name}##{@unknown.number} (canceled)"
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, includes(linked))

      candidates = @pipeline.release_candidates('default')

      refute_includes candidates, @pending
      assert_predicate @pending.reload, :rejected?
      assert_equal 'with_merge_request_issue', @pending.rejection_reason
      assert_predicate @unknown.reload, :canceled?
    end

    test "#release_candidates rejects a pull request whose linked pull request is rejected in the same run" do
      @unknown.update_column(:merge_request_id, @pending.id)
      @pipeline.release_candidates('default')
      linked = "#{@stack.repository.full_name}##{@unknown.number} (rejected)"
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @unknown.number, regexp_matches(/not mergeable yet/))
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, includes(linked))

      travel(MergeRequest::MERGEABILITY_TIMEOUT + 1.minute) do
        refute_includes @pipeline.release_candidates('default'), @pending
      end

      assert_predicate @pending.reload, :rejected?
      assert_equal 'with_merge_request_issue', @pending.rejection_reason
      assert_predicate @unknown.reload, :rejected?
      assert_equal 'not_mergeable', @unknown.rejection_reason
    end

    test "#release_candidates rejects a pull request whose linked pull request needs revalidation" do
      @unknown.update_columns(merge_request_id: @pending.id, merge_status: 'revalidating')
      linked = "#{@stack.repository.full_name}##{@unknown.number} (revalidating)"
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, includes(linked))

      refute_includes @pipeline.release_candidates('default'), @pending

      assert_predicate @pending.reload, :rejected?
      assert_predicate @unknown.reload, :revalidating?
    end

    test "#valid_with_merge_requests leaves out a linked pull request that is no longer queued" do
      @unknown.update_columns(merge_request_id: @pending.id, merge_status: 'canceled', mergeable: false)
      MergeRequest.any_instance.unstub(:reject_unless_mergeable!)
      Shipit.github.api.expects(:add_comment).never

      assert_empty @pipeline.valid_with_merge_requests([@pending], Pipeline::MERGE_MODE_DEFAULT)
      assert_predicate @unknown.reload, :canceled?
    end

    test "#release_candidates rejects the linked pull requests that are still queued when another one left" do
      queued = shipit_merge_requests(:shipit_mergeable_pending_ci)
      queued.update_column(:merge_request_id, @pending.id)
      @unknown.update_columns(merge_request_id: @pending.id, merge_status: 'canceled')
      linked = "#{@stack.repository.full_name}##{@unknown.number} (canceled)"
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, includes(linked))
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, queued.number, includes(linked))

      candidates = @pipeline.release_candidates('default')

      refute_includes candidates, @pending
      assert_predicate @pending.reload, :rejected?
      assert_predicate queued.reload, :rejected?
      assert_equal 'with_merge_request_issue', queued.rejection_reason
      assert_predicate @unknown.reload, :canceled?
    end

    test "#train_passengers takes pull requests in queue order up to the cap of the stack" do
      third = shipit_merge_requests(:shipit_mergeable_pending_ci)
      train_config('max_prs' => 2)

      assert_equal [@pending, @unknown], @pipeline.train_passengers([@pending, @unknown, third])
    end

    test "#train_passengers has no cap when max_prs is 0" do
      third = shipit_merge_requests(:shipit_mergeable_pending_ci)
      train_config('max_prs' => 0)

      assert_equal [@pending, @unknown, third], @pipeline.train_passengers([@pending, @unknown, third])
    end

    test "#train_passengers counts a linked pull request against the cap" do
      third = shipit_merge_requests(:shipit_mergeable_pending_ci)
      third.update_column(:merge_request_id, @unknown.id)
      train_config('max_prs' => 2)

      assert_equal [@pending], @pipeline.train_passengers([@pending, @unknown.reload])
    end

    test "#train_passengers leaves a pull request for the next train when it goes over the commit cap" do
      third = shipit_merge_requests(:shipit_mergeable_pending_ci)
      train_config('max_prs' => 0, 'max_commits' => 5)
      @pending.stubs(:commits_count).returns(3)
      @unknown.stubs(:commits_count).returns(4)
      third.stubs(:commits_count).returns(2)

      assert_equal [@pending, third], @pipeline.train_passengers([@pending, @unknown, third])
    end

    test "#train_passengers boards the first pull request even when it is over the commit cap" do
      train_config('max_commits' => 5)
      @pending.stubs(:commits_count).returns(9)
      @unknown.stubs(:commits_count).returns(1)

      assert_equal [@pending], @pipeline.train_passengers([@pending, @unknown])
    end

    test "#build_modes builds the mode of the oldest request first, after emergency and promote" do
      MergeRequest.where(stack: @stack).update_all(merge_status: 'canceled')
      @pending.update_columns(merge_status: 'pending', mode: 'default', merge_requested_at: 9.minutes.ago)
      @unknown.update_columns(merge_status: 'pending', mode: 'single', merge_requested_at: 5.minutes.ago)

      assert_equal %w(emergency promote default single), @pipeline.build_modes

      @unknown.update_columns(merge_requested_at: 12.minutes.ago)

      assert_equal %w(emergency promote single default), @pipeline.build_modes
    end

    test ".default_mode is the train, and single for a stack with `merge.train: false`" do
      assert_equal Pipeline::MERGE_MODE_TRAIN, Pipeline.default_mode(@stack)

      train_config(false)

      assert_equal Pipeline::MERGE_MODE_SINGLE, Pipeline.default_mode(@stack.reload)
    end

    test "#remove_invalid_merge_requests takes a pull request into a train when its ticket checks are green" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@pending, 'unit', 'success')
      Shipit.github.api.expects(:add_comment).never

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests uses the newest result of a ticket check" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'failure', created_at: 10.minutes.ago)
      ticket_status(@pending, 'lint', 'success')

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests reads a ticket check from a check run" do
      ticket_config(%w(lint))
      @pending.head.check_runs.create!(stack: @stack, name: 'lint', conclusion: 'success', github_id: 77, title: 'ok')

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests keeps a pull request in the queue while a ticket check runs, and comments one time" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@pending, 'unit', 'pending')
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, regexp_matches(/waits for its ticket.*`unit`/m)).once

      2.times { assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN) }

      assert_predicate @pending.reload, :pending?
    end

    test "#remove_invalid_merge_requests starts the ticket checks that have no run on the last commit" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(unit)).once

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests tells the author that Shipit started a missing ticket check" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'pending')
      TicketRun.stubs(:request).returns(true)
      Shipit.github.api.expects(:add_comment).with(
        @stack.repository.full_name, @pending.number,
        regexp_matches(/Shipit started `unit`, which had no run.*stays in the merge queue.*do not need to comment/m),
      ).once

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests starts no ticket checks while every check runs" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.expects(:request).never

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests rejects a pull request when a ticket check failed" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.expects(:add_comment).with(@stack.repository.full_name, @pending.number, regexp_matches(/`lint`/))

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)

      assert_predicate @pending.reload, :rejected?
      assert_equal 'ticket_failed', @pending.rejection_reason
    end

    test "#remove_invalid_merge_requests runs the failed ticket checks again on the second /shipit" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'failure')
      ticket_status(@pending, 'unit', 'success')
      Shipit.github.api.stubs(:add_comment)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      assert_predicate @pending.reload, :rejected?

      travel(2.minutes) do
        @pending.update!(merge_status: 'pending', rejection_reason: nil)
        TicketRun.expects(:request)
          .with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(lint), force: true).once
        Shipit.github.api.expects(:add_comment)
          .with(@stack.repository.full_name, @pending.number, regexp_matches(/started these ticket checks again: `lint`/)).once

        assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
        assert_predicate @pending.reload, :pending?

        # The next check of the queue still sees the old failure, and the pull request waits.
        assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
        assert_predicate @pending.reload, :pending?
        assert_predicate @pending, :waiting_for_ticket?
      end
    end

    test "#remove_invalid_merge_requests takes the pull request when the new run of the ticket check passes" do
      rerun_failed_lint

      travel(8.minutes) do
        ticket_status(@pending, 'lint', 'success')

        assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      end
    end

    test "#remove_invalid_merge_requests rejects the pull request when the new run of the ticket check fails" do
      rerun_failed_lint

      travel(8.minutes) do
        ticket_status(@pending, 'lint', 'failure')

        assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
        assert_equal 'ticket_failed', @pending.reload.rejection_reason
        assert_predicate @pending, :ticket_rerun_due?
      end
    end

    test "#remove_invalid_merge_requests gives a new commit no rerun for the failure of the old commit" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.stubs(:add_comment)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      assert_predicate @pending.reload, :ticket_rerun_due?

      @pending.update!(head: shipit_commits(:second))

      refute_predicate @pending, :ticket_rerun_due?
    end

    test "#remove_invalid_merge_requests rejects a pull request when a ticket check gives no result in time" do
      ticket_config(%w(lint))
      Shipit.github.api.stubs(:add_comment)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)

      travel(MergeRequest::TICKET_TIMEOUT + 1.minute) do
        assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      end

      assert_predicate @pending.reload, :rejected?
      assert_equal 'ticket_missing', @pending.rejection_reason
    end

    test "#remove_invalid_merge_requests asks for a ticket in single mode, with `merge.train: false`" do
      ticket_config(%w(lint), train: false)
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.stubs(:add_comment)

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_SINGLE)
      assert_equal 'ticket_failed', @pending.reload.rejection_reason
      assert_equal Pipeline::MERGE_MODE_SINGLE, Pipeline.default_mode(@stack.reload)
    end

    test "#remove_invalid_merge_requests takes a single pull request while a ticket check runs, with no comment" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.expects(:add_comment).never
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(unit)).twice

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_SINGLE)
      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_PROMOTE)
    end

    test "#ticket_before_merge? is true for a green ticket, and asks GitHub one time for it" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success')

      assert @pipeline.ticket_before_merge?(@pending)

      MergeRequest.any_instance.expects(:ticket).never
      assert @pipeline.ticket_before_merge?(MergeRequest.find(@pending.id))
    end

    test "#ticket_before_merge? reads the ticket again when a newer run of a check failed after a pass" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success', created_at: 10.minutes.ago)
      assert @pipeline.ticket_before_merge?(@pending)
      ticket_status(@pending, 'lint', 'failure', created_at: 5.minutes.ago)
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      assert_empty @pipeline.remove_invalid_merge_requests([MergeRequest.find(@pending.id)], Pipeline::MERGE_MODE_SINGLE)

      travel(2.minutes) do
        @pending.reload.update!(merge_status: 'pending', rejection_reason: nil)
        again = MergeRequest.find(@pending.id)
        assert_equal [again], @pipeline.remove_invalid_merge_requests([again], Pipeline::MERGE_MODE_SINGLE)

        refute @pipeline.ticket_before_merge?(MergeRequest.find(@pending.id))
      end
    end

    test "#ticket_before_merge? takes a pull request with a failed ticket check out of the queue" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.expects(:add_comment).with(
        @stack.repository.full_name, @pending.number, regexp_matches(/`lint`.*stops its CI/m)
      )

      refute @pipeline.ticket_before_merge?(@pending)

      assert_equal 'ticket_failed', @pending.reload.rejection_reason
      assert_predicate @pending, :ticket_rerun_due?
    end

    test "#ticket_before_merge? waits for a ticket check that runs, and starts the ones without a run" do
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.expects(:add_comment).never
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(unit)).once

      refute @pipeline.ticket_before_merge?(@pending)

      assert_predicate @pending.reload, :pending?
    end

    test "#ticket_before_merge? takes a pull request out of the queue when its ticket gives no result in time" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'pending', created_at: 1.minute.ago)
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      refute @pipeline.ticket_before_merge?(@pending)

      travel(MergeRequest::TICKET_TIMEOUT + 1.minute) do
        refute @pipeline.ticket_before_merge?(MergeRequest.find(@pending.id))
      end

      assert_equal 'ticket_missing', @pending.reload.rejection_reason
    end

    test "#release_candidates takes a single root while a linked pull request waits for its ticket" do
      MergeRequest.where(stack: @stack).where.not(id: [@pending.id, @unknown.id]).update_all(merge_status: 'canceled')
      @pending.update_column(:mode, Pipeline::MERGE_MODE_SINGLE)
      @unknown.update_columns(merge_request_id: @pending.id, mergeable: true, mode: Pipeline::MERGE_MODE_SINGLE)
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@unknown, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)

      assert_equal [@pending], @pipeline.release_candidates(Pipeline::MERGE_MODE_SINGLE)
    end

    test "#remove_invalid_merge_requests takes a single pull request on the second /shipit, and the merge waits for the rerun" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_SINGLE)

      travel(2.minutes) do
        @pending.update!(merge_status: 'pending', rejection_reason: nil)
        TicketRun.expects(:request).with(
          @stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(lint), force: true
        ).once

        assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_SINGLE)
        refute @pipeline.ticket_before_merge?(MergeRequest.find(@pending.id))
      end

      assert_predicate @pending.reload, :pending?
    end

    test "#release_candidates takes a single root when the second /shipit starts the ticket rerun of a linked pull request" do
      MergeRequest.where(stack: @stack).where.not(id: [@pending.id, @unknown.id]).update_all(merge_status: 'canceled')
      @pending.update_column(:mode, Pipeline::MERGE_MODE_SINGLE)
      @unknown.update_columns(
        merge_request_id: @pending.id, mergeable: true, mode: Pipeline::MERGE_MODE_SINGLE, head_id: shipit_commits(:fourth).id
      )
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@unknown.reload, 'lint', 'failure')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      assert_empty @pipeline.release_candidates(Pipeline::MERGE_MODE_SINGLE)
      assert_equal 'ticket_failed', @unknown.reload.rejection_reason

      travel(2.minutes) do
        [@pending, @unknown].each { |mr| mr.reload.update!(merge_status: 'pending', rejection_reason: nil) }
        Shipit.github.api.expects(:add_comment).with(
          @stack.repository.full_name, @unknown.number, regexp_matches(/started these ticket checks again.*merges only when/m)
        )

        assert_equal [@pending], @pipeline.release_candidates(Pipeline::MERGE_MODE_SINGLE)
      end

      assert_predicate @pending.reload, :pending?
      assert_predicate @unknown.reload, :pending?
    end

    test "#remove_invalid_merge_requests takes a train pull request that is alone in the queue while a ticket check runs" do
      alone_in_queue(@pending)
      ticket_config(%w(lint unit))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.expects(:add_comment).never
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(unit)).once

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#remove_invalid_merge_requests keeps a train pull request in the queue when another pull request waits too" do
      alone_in_queue(@pending)
      shipit_merge_requests(:shipit_pending_unmergeable).update_columns(merge_status: 'pending')
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
    end

    test "#release_candidates takes a train root that is alone in the queue while a linked pull request waits for its ticket" do
      alone_in_queue(@pending)
      @unknown.update_columns(
        merge_status: 'pending', merge_request_id: @pending.id, mergeable: true, head_id: shipit_commits(:fourth).id
      )
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@unknown.reload, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)

      assert_equal [@pending], @pipeline.release_candidates(Pipeline::MERGE_MODE_TRAIN)
    end

    test "#queue_message names the ticket checks of a train pull request that is alone as a condition of the merge" do
      alone_in_queue(@pending)
      ticket_config(%w(lint))

      msg = @pipeline.queue_message(@pending.reload)

      assert_includes msg, "The pull request merges only when these checks are green on the last commit: `lint`."
    end

    test "#queue_message gives a lone train pull request the merge condition while Shipit still fetches it" do
      alone_in_queue(@pending)
      @pending.update_column(:merge_status, 'fetching')
      ticket_config(%w(lint))

      msg = @pipeline.queue_message(@pending.reload)

      assert_includes msg, "The pull request merges only when these checks are green on the last commit: `lint`."
    end

    test "#remove_invalid_merge_requests asks for no ticket in emergency mode" do
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'failure')

      assert_equal [@pending], @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_EMERGENCY)
    end

    test "#remove_invalid_merge_requests waits for a new run when the last run of a ticket check was canceled" do
      ticket_config(%w(lint))
      @pending.head.check_runs.create!(stack: @stack, name: 'lint', conclusion: 'cancelled', github_id: 78, title: 'stopped')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(lint)).once

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      assert_predicate @pending.reload, :pending?
    end

    test "#remove_invalid_merge_requests starts the checks again when a ticket check stays in progress too long" do
      ticket_config(%w(lint))
      @pending.head.check_runs.create!(
        stack: @stack, name: 'lint', conclusion: nil, github_id: 79, title: 'running',
        created_at: (MergeRequest::TICKET_TIMEOUT + 1.minute).ago,
      )
      Shipit.github.api.stubs(:add_comment)
      TicketRun.expects(:request).with(@stack, sha: @pending.head.sha, branch: @pending.branch, checks: %w(lint)).once

      assert_empty @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      assert_predicate @pending.reload, :pending?
    end

    test "a rejection for another reason ends the ticket wait too" do
      ticket_config(%w(lint))
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_SINGLE)

      @pending.reject!('requires_rebase')

      refute_predicate @pending, :ticket_timed_out?
      assert_predicate @pending, :ticket_wait_started?
    end

    test "a cancel ends the ticket wait, so the next /shipit on the same commit waits the full time again" do
      ticket_config(%w(lint))
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)

      @pending.cancel!

      refute_predicate @pending, :ticket_timed_out?
      assert_predicate @pending, :ticket_wait_started?
    end

    test "#release_candidates skips a root without a rejection while a linked pull request waits for its ticket" do
      other = shipit_merge_requests(:shipit_pending_unmergeable)
      MergeRequest.where(stack: @stack).where.not(id: [@pending.id, @unknown.id, other.id])
        .update_all(merge_status: 'canceled')
      other.update_columns(merge_status: 'pending', mode: Pipeline::MERGE_MODE_SINGLE)
      @unknown.update_columns(merge_request_id: @pending.id, mergeable: true, head_id: shipit_commits(:fourth).id)
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'success')
      ticket_status(@unknown.reload, 'lint', 'pending')
      Shipit.github.api.stubs(:add_comment)

      assert_empty @pipeline.release_candidates(Pipeline::MERGE_MODE_TRAIN)

      assert_predicate @pending.reload, :pending?
      assert_predicate @unknown.reload, :pending?
    end

    test "#stats lists the pending pull requests of a stack in the order of the queue" do
      by_id = @stack.merge_requests.pending.order(:id).to_a
      by_id.each_with_index { |mr, index| mr.update_column(:merge_requested_at, (index + 1).minutes.ago) }
      name = @stack.repository.full_name

      assert_operator by_id.size, :>=, 2
      assert_equal by_id.reverse.map { |mr| "/#{name}/pull/#{mr.number}" }, @pipeline.stats[:merge_queue][name]
    end

    test "#stats lists an emergency pull request before the older requests" do
      @unknown.update_columns(mode: Pipeline::MERGE_MODE_EMERGENCY, merge_requested_at: Time.now.utc)
      name = @stack.repository.full_name

      assert_equal "/#{name}/pull/#{@unknown.number}", @pipeline.stats[:merge_queue][name].first
    end

    test "#stats lists a linked pull request at the position of its root" do
      @unknown.update_columns(merge_request_id: @pending.id, merge_requested_at: Time.now.utc)
      @pending.update_column(:merge_requested_at, 1.hour.ago)
      name = @stack.repository.full_name

      links = [@pending, @unknown].map { |mr| "/#{name}/pull/#{mr.number}" }
      assert_equal links, @pipeline.stats[:merge_queue][name].first(2)
    end

    test "#queue_message says the CI starts now when no CI runs and no pull request waits before it" do
      queue_in_order(@pending)

      assert_equal "Shipit starts the CI for this pull request within a minute.", @pipeline.queue_message(@pending)
    end

    test "#queue_message gives the place in the queue and the expected times" do
      travel_to(Time.utc(2026, 11, 17, 12, 0)) do
        queue_in_order(@unknown, @pending)
        finished_build(minutes: 40)
        finished_build(minutes: 50)
        finished_build(minutes: 60)
        running = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-RUNNING', created_at: 10.minutes.ago)
        running.tasks_running

        msg = @pipeline.queue_message(@pending)

        # 40 minutes left in the running CI, then one CI for @unknown.
        assert_includes msg, "number 2 in the merge queue"
        assert_includes msg, "CI #{running.id} runs now (started 10 minutes ago)"
        assert_includes msg, "Expected CI start: about 13:30 UTC"
        assert_includes msg, "Expected merge: about 14:20 UTC (a CI takes about 50 minutes)"
      end
    end

    test "#queue_message names the ticket checks of a train before the CI starts" do
      queue_in_order(@pending)
      ticket_config(%w(lint unit))
      @pending.update_column(:mode, Pipeline::MERGE_MODE_TRAIN)

      msg = @pipeline.queue_message(@pending.reload)

      assert_includes msg, "The CI starts only when these checks are green on the last commit: `lint`, `unit`."
    end

    test "#queue_message names the ticket checks of a single pull request as a condition of the merge" do
      queue_in_order(@pending)
      ticket_config(%w(lint unit))

      msg = @pipeline.queue_message(@pending.reload)

      assert_includes msg, "The pull request merges only when these checks are green on the last commit: `lint`, `unit`."
    end

    test "#queue_message names no ticket checks for an emergency merge" do
      queue_in_order(@pending)
      ticket_config(%w(lint))
      @pending.update_column(:mode, Pipeline::MERGE_MODE_EMERGENCY)

      refute_includes @pipeline.queue_message(@pending.reload), "checks are green"
    end

    test "#queue_message gives no times before a CI of the pipeline finished" do
      queue_in_order(@unknown, @pending)

      msg = @pipeline.queue_message(@pending)

      assert_includes msg, "number 2 in the merge queue"
      refute_includes msg, "Expected"
    end

    test "#queue_message puts a promoted pull request that is still in fetching before the queued ones" do
      travel_to(Time.utc(2026, 11, 17, 12, 0)) do
        queue_in_order(@unknown)
        @pending.update_columns(merge_status: 'fetching', mode: Pipeline::MERGE_MODE_PROMOTE)
        finished_build(minutes: 50)
        running = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-RUNNING', created_at: 10.minutes.ago)
        running.tasks_running

        msg = @pipeline.queue_message(@pending.reload)

        # The promoted pull request runs in the next CI, when the 40 minutes of the running CI end.
        assert_includes msg, "number 1 in the merge queue"
        assert_includes msg, "Expected CI start: about 12:40 UTC"
        assert_includes msg, "Expected merge: about 13:30 UTC (a CI takes about 50 minutes)"
      end
    end

    test "#queue_message puts a train pull request that is still in fetching after the queued ones" do
      MergeRequest.where(stack: @stack).where.not(id: [@pending.id, @unknown.id]).update_all(merge_status: 'canceled')
      queue_in_order(@unknown)
      @pending.update_columns(merge_status: 'fetching', mode: Pipeline::MERGE_MODE_TRAIN)

      assert_includes @pipeline.queue_message(@pending.reload), "number 2 in the merge queue"
    end

    test "#queue_message says the CI starts now for a pull request in fetching that nothing waits before" do
      MergeRequest.where(stack: @stack).where.not(id: @pending.id).update_all(merge_status: 'canceled')
      @pending.update_columns(merge_status: 'fetching', mode: Pipeline::MERGE_MODE_PROMOTE)

      assert_equal "Shipit starts the CI for this pull request within a minute.", @pipeline.queue_message(@pending.reload)
    end

    private

    # The only pending pull request of the stack, in train mode.
    def alone_in_queue(merge_request)
      MergeRequest.where(stack: @stack).where.not(id: merge_request.id).update_all(merge_status: 'canceled')
      merge_request.update_columns(merge_status: 'pending', mode: Pipeline::MERGE_MODE_TRAIN)
    end

    def ticket_config(checks, train: nil)
      ticket = checks.map { |check| [check, "start #{check}"] }.to_h
      config = { 'ci' => { 'ticket' => ticket } }
      config['merge'] = { 'train' => train } unless train.nil?
      @stack.update!(cached_deploy_spec: DeploySpec.new(config))
      [@pending, @unknown].each { |merge_request| merge_request.stack.reload }
    end

    def train_config(train)
      @stack.update!(cached_deploy_spec: DeploySpec.new('merge' => { 'train' => train }))
      [@pending, @unknown].each { |merge_request| merge_request.stack.reload }
    end

    # A failed ticket check, a rejection, a second /shipit two minutes later, and the rerun.
    def rerun_failed_lint
      ticket_config(%w(lint))
      ticket_status(@pending, 'lint', 'failure')
      Shipit.github.api.stubs(:add_comment)
      TicketRun.stubs(:request)
      @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      travel(2.minutes) do
        @pending.update!(merge_status: 'pending', rejection_reason: nil)
        @pipeline.remove_invalid_merge_requests([@pending], Pipeline::MERGE_MODE_TRAIN)
      end
      assert_predicate(@pending.reload, :pending?)
    end

    def ticket_status(merge_request, context, state, created_at: Time.now.utc)
      merge_request.head.statuses.create!(stack: @stack, context: context, state: state, created_at: created_at)
    end

    # The given pull requests first, in this order, before the other pending ones.
    def queue_in_order(*merge_requests)
      @stack.merge_requests.pending.update_all(mode: Pipeline::MERGE_MODE_SINGLE, merge_requested_at: 1.hour.ago)
      merge_requests.each_with_index do |mr, index|
        mr.update_column(:merge_requested_at, (10 - index).days.ago)
      end
    end

    def finished_build(minutes:)
      build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-DONE')
      build.completed
      build.update_columns(created_at: 1.day.ago, updated_at: 1.day.ago + minutes.minutes)
    end
  end
end
