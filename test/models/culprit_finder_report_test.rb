# frozen_string_literal: true
require 'test_helper'

module Shipit
  class CulpritFinderReportTest < ActiveSupport::TestCase
    setup do
      @stack = shipit_stacks(:shipit)
      @pipeline = Pipeline.create!(name: 'shipit-test', environment: 'integration')
      @culprit = shipit_merge_requests(:shipit_pending)
      @other = shipit_merge_requests(:shipit_pending_unmergeable)
    end

    test "the other pull requests pass without the named one: the finder is right" do
      train(culprit_pr: @culprit.number)
      build('completed', [@other])

      assert_verdict CulpritFinderReport::CONFIRMED
    end

    test "the named pull request passes with the same commit: the finder is wrong" do
      train(culprit_pr: @culprit.number)
      build('completed', [@other])
      build('failed', [@culprit])
      build('completed', [@culprit])

      assert_verdict CulpritFinderReport::WRONG
    end

    test "the named pull request passes with a new commit: that CI says nothing" do
      train(culprit_pr: @culprit.number)
      build('completed', [@culprit], head: shipit_commits(:first))

      assert_verdict CulpritFinderReport::UNKNOWN
    end

    test "only the named pull request fails alone: the finder is right" do
      train(culprit_pr: @culprit.number)
      build('failed', [@culprit])

      assert_verdict CulpritFinderReport::CONFIRMED
    end

    test "every pull request fails alone, as in an outage: unknown" do
      train(culprit_pr: @culprit.number)
      build('failed', [@culprit])
      build('failed', [@other])

      assert_verdict CulpritFinderReport::UNKNOWN
    end

    test "a failed train, a canceled CI or no later CI: unknown" do
      train(culprit_pr: @culprit.number)
      assert_verdict CulpritFinderReport::UNKNOWN

      build('failed', [@culprit, @other])
      build('canceled', [@culprit])
      assert_verdict CulpritFinderReport::UNKNOWN
    end

    test "a pull request that is connected to the named one does not have to pass" do
      third = shipit_merge_requests(:cyclimse_pending_merged)
      @other.update!(with_parent_merge_request: @culprit)
      train({ culprit_pr: @culprit.number }, merge_requests: [@culprit, @other, third])
      build('completed', [third])

      assert_verdict CulpritFinderReport::CONFIRMED
    end

    test "no culprit, and the same commits pass: the finder is right" do
      train({ culprit_pr: nil }, decision: RedTrain::DECISION_NO_CULPRIT)
      build('completed', [@culprit, @other])

      assert_nil report.rows.first.culprit
      assert_verdict CulpritFinderReport::CONFIRMED
    end

    test "no culprit, but one pull request fails alone and the other passes: the finder is wrong" do
      train({ culprit_pr: nil }, decision: RedTrain::DECISION_NO_CULPRIT)
      build('failed', [@culprit])
      assert_verdict CulpritFinderReport::UNKNOWN

      build('completed', [@other])
      assert_verdict CulpritFinderReport::WRONG
    end

    test "the summary counts the answers that Shipit acted on apart from the hints" do
      train(culprit_pr: @culprit.number)
      train({ culprit_pr: @other.number }, decision: RedTrain::DECISION_LOW_CONFIDENCE)
      train(nil, decision: RedTrain::DECISION_LOW_CONFIDENCE)
      build('completed', [@other])

      summary = report.summary
      assert_equal 3, summary[:red_trains]
      assert_equal({ 'culprit_rejected' => 1, 'low_confidence' => 2 }, summary[:decisions])
      assert_equal({ answers: 1, confirmed: 1, wrong: 0, unknown: 0, accuracy: 1.0 }, summary[:acted])
      assert_equal({ answers: 1, confirmed: 0, wrong: 1, unknown: 0, accuracy: 0.0 }, summary[:hint])
      assert_equal 0.5, summary[:all][:accuracy]
      assert_nil summary[:no_culprit][:accuracy]
    end

    test "an answer that names a pull request outside the train has no row" do
      train({ culprit_pr: 999_999 }, decision: RedTrain::DECISION_LOW_CONFIDENCE)
      train({ culprit_pr: @other.number, culprit_repo: 'another-repo' }, decision: RedTrain::DECISION_LOW_CONFIDENCE)

      assert_empty report.rows
    end

    test "the report keeps to the environment, the days and the confidence asked" do
      red = train(culprit_pr: @culprit.number)

      assert_empty CulpritFinderReport.new(environment: 'production').rows
      assert_empty CulpritFinderReport.new(since: 1.minute.from_now).rows
      assert_empty CulpritFinderReport.new(min_confidence: 0.95).rows
      assert_match(/^CI #{red.id}: .*##{@culprit.number}, confidence 0.9, acted => unknown$/, report.to_s)
      assert_match(/^acted: answers 1, confirmed 0, wrong 0, unknown 1, accuracy -$/, report.to_s)
    end

    private

    def report
      CulpritFinderReport.new(environment: 'integration')
    end

    def assert_verdict(verdict)
      assert_equal([verdict], report.rows.map(&:verdict))
    end

    def train(answer, decision: RedTrain::DECISION_CULPRIT_REJECTED, merge_requests: [@culprit, @other])
      build('failed', merge_requests, mode: Pipeline::MERGE_MODE_TRAIN, train_decision: decision,
            culprit_merge_request: decision == RedTrain::DECISION_CULPRIT_REJECTED ? @culprit : nil,
            culprit_finder_answer: answer && { confidence: 0.9, **answer }.to_json)
    end

    def build(status, merge_requests, head: nil, **attributes)
      build = PredictiveBuild.create!(pipeline: @pipeline, branch: 'PREDICTIVE-BRANCH-X', status: status, **attributes)
      branch = PredictiveBranch.create!(
        predictive_build: build, branch: build.branch, stack: @stack, stack_commit: shipit_commits(:fifth)
      )
      merge_requests.each do |merge_request|
        PredictiveMergeRequest.create!(
          merge_request: merge_request, predictive_branch: branch,
          head: head || merge_request.head || shipit_commits(:second),
        )
      end
      build
    end
  end
end
