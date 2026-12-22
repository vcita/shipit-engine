# frozen_string_literal: true

module Shipit
  # Shows how often the culprit finder was right about a red train, also when Shipit did not act on the
  # answer. The evidence is the later CIs of the same commits. A new commit can contain the fix, so a CI of
  # it says nothing about the answer.
  class CulpritFinderReport
    CONFIRMED = 'confirmed'
    WRONG = 'wrong'
    UNKNOWN = 'unknown'

    ACTED_DECISIONS = [RedTrain::DECISION_CULPRIT_REJECTED, RedTrain::DECISION_NO_CULPRIT].freeze

    # `culprit` is nil when the finder answered that no pull request of the train caused the failure.
    Row = Struct.new(:build, :culprit, :confidence, :acted, :verdict, keyword_init: true)

    def initialize(since: 7.days.ago, environment: nil, min_confidence: 0)
      @since = since
      @environment = environment
      @min_confidence = min_confidence
    end

    def trains
      @trains ||= begin
        scope = PredictiveBuild.where.not(train_decision: nil).where('predictive_builds.created_at >= ?', @since)
        scope = scope.joins(:pipeline).where(pipelines: { environment: @environment }) if @environment
        scope.order(:id).to_a
      end
    end

    def rows
      @rows ||= trains.map { |build| row(build) }.compact
    end

    def summary
      {
        red_trains: trains.size,
        decisions: trains.group_by(&:train_decision).transform_values(&:size),
        all: tally(rows),
        acted: tally(rows.select(&:acted)),
        hint: tally(rows.reject(&:acted)),
        named: tally(rows.select(&:culprit)),
        no_culprit: tally(rows.reject(&:culprit)),
      }
    end

    def to_s
      lines = ["Derail Detector, red trains since #{@since.to_date}#{" on #{@environment}" if @environment}"]
      summary.each do |key, value|
        value = value.map { |name, count| "#{name} #{count.nil? ? '-' : count}" }.join(', ') if value.is_a?(Hash)
        lines << "#{key}: #{value}"
      end
      rows.each do |row|
        culprit = row.culprit ? "#{row.culprit.stack.github_repo_name}##{row.culprit.number}" : 'no culprit'
        action = row.acted ? 'acted' : 'hint'
        lines << "CI #{row.build.id}: #{culprit}, confidence #{row.confidence}, #{action} => #{row.verdict}"
      end
      lines.join("\n")
    end

    private

    def tally(rows)
      verdicts = rows.group_by(&:verdict).transform_values(&:size)
      confirmed = verdicts.fetch(CONFIRMED, 0)
      wrong = verdicts.fetch(WRONG, 0)
      {
        answers: rows.size,
        confirmed: confirmed,
        wrong: wrong,
        unknown: verdicts.fetch(UNKNOWN, 0),
        accuracy: (confirmed + wrong).zero? ? nil : (confirmed.to_f / (confirmed + wrong)).round(2),
      }
    end

    def row(build)
      answer = JSON.parse(build.culprit_finder_answer.presence || '{}')
      confidence = Float(answer['confidence'], exception: false)
      return if confidence.nil? || confidence < @min_confidence

      tested = build.predictive_branches.flat_map { |branch| branch.predictive_merge_requests.to_a }
      culprit = build.culprit_merge_request || RedTrain.named_in(answer, tested.map(&:merge_request))
      return if culprit.nil? && answer['culprit_pr'].present?

      Row.new(
        build: build,
        culprit: culprit,
        confidence: confidence,
        acted: build.train_decision.in?(ACTED_DECISIONS),
        verdict: culprit ? named_verdict(build, tested, culprit) : no_culprit_verdict(build, tested),
      )
    end

    def named_verdict(build, tested, culprit)
      named = tested.find { |pmr| pmr.merge_request == culprit }
      others = tested.reject { |pmr| root_of(pmr.merge_request) == root_of(culprit) }
      return WRONG if passed?(named, build)
      return CONFIRMED if others.any? && others.all? { |pmr| passed?(pmr, build) }

      # In an outage the other pull requests fail alone too, and then the failure blames nobody.
      return CONFIRMED if failed_alone?(named, build) && others.none? { |pmr| failed_alone?(pmr, build) }

      UNKNOWN
    end

    def no_culprit_verdict(build, tested)
      passed, rest = tested.partition { |pmr| passed?(pmr, build) }
      return CONFIRMED if rest.empty?
      return WRONG if passed.any? && rest.any? { |pmr| failed_alone?(pmr, build) }

      UNKNOWN
    end

    def passed?(pmr, build)
      later_builds(pmr, build).any?(&:completed?)
    end

    def failed_alone?(pmr, build)
      later_builds(pmr, build).any? { |later| later.failed? && alone?(later) }
    end

    def later_builds(pmr, build)
      @later_builds ||= {}
      @later_builds[pmr.id] ||= PredictiveBuild.joins(predictive_branches: :predictive_merge_requests)
        .where(predictive_merge_requests: { merge_request_id: pmr.merge_request_id, head_id: pmr.head_id })
        .where('predictive_builds.id > ?', build.id)
        .where(status: %w(completed failed))
        .distinct.to_a
    end

    # Pull requests that are connected with `with:` always run together.
    def alone?(build)
      build.predictive_branches.flat_map(&:predictive_merge_requests).map { |pmr| root_of(pmr.merge_request) }.uniq.one?
    end

    def root_of(merge_request)
      merge_request.with_parent_merge_request || merge_request
    end
  end
end
