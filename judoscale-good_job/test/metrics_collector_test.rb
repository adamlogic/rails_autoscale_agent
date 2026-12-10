# frozen_string_literal: true

require "test_helper"
require "judoscale/good_job/metrics_collector"

class Delayable < ActiveJob::Base
  retry_on StandardError

  def perform(succeed = true)
    raise "boom" unless succeed
  end
end

module Judoscale
  describe GoodJob::MetricsCollector do
    subject { GoodJob::MetricsCollector.new }

    # Busy jobs are tracked by default; tests that cover busy jobs turn it back on.
    before { Judoscale::Config.instance.good_job.track_busy_jobs = false }

    def clear_enqueued_jobs
      ActiveRecord::Base.connection.execute("DELETE FROM good_jobs")
    end

    # Counts the queries the block runs, ignoring schema lookups.
    def count_queries(&block)
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &block)
      count
    end

    describe "#collect" do
      after {
        clear_enqueued_jobs
        subject.clear_queues
      }

      it "collects latency for each queue, using the oldest enqueued job" do
        now = Time.now.utc

        freeze_time now - 0.15 do
          Delayable.set(queue: "default").perform_later
        end

        metrics = freeze_time now do
          Delayable.set(queue: "default").perform_later
          Delayable.set(queue: "high").perform_later

          subject.collect
        end

        _(metrics.size).must_equal 4
        _(metrics.map(&:queue_name).uniq.sort).must_equal %w[default high]

        metrics_hash = metrics.select { |m| m.identifier == :qt }.to_h { |m| [m.queue_name, m] }

        _(metrics_hash["default"].queue_name).must_equal "default"
        _(metrics_hash["default"].value).must_be_within_delta 150, 1
        _(metrics_hash["default"].identifier).must_equal :qt
        _(metrics_hash["high"].queue_name).must_equal "high"
        _(metrics_hash["high"].value).must_be_within_delta 0, 1
        _(metrics_hash["high"].identifier).must_equal :qt

        depths = metrics.select { |m| m.identifier == :qd }.to_h { |m| [m.queue_name, m.value] }
        _(depths).must_equal({"default" => 2, "high" => 1})
      end

      it "always collects for known queues" do
        Delayable.set(queue: "high").perform_later

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "high"

        Delayable.set(queue: "default").perform_later

        metrics = subject.collect

        _(metrics.map(&:queue_name).uniq.sort).must_equal %w[default high]

        clear_enqueued_jobs
        metrics = subject.collect

        _(metrics.size).must_equal 4
        _(metrics.map(&:queue_name).uniq.sort).must_equal %w[default high]
      end

      it "always collects for queues with completed jobs" do
        metrics = subject.collect

        _(metrics).must_be :empty?

        now = Time.now.utc
        freeze_time(now - 0.15) { Delayable.set(queue: "default").perform_later }
        metrics = freeze_time(now) { subject.collect }

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_be_within_delta 150, 1

        ::GoodJob::JobPerformer.new("default").next
        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "ignores future jobs" do
        Delayable.set(queue: "default", wait: 10.seconds).perform_later

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "ignores failed jobs waiting on retry" do
        Delayable.set(queue: "default").perform_later(false)
        ::GoodJob::JobPerformer.new("default").next

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "collects metrics for jobs without a queue name" do
        metrics = freeze_time do
          Delayable.perform_later

          subject.collect
        end

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_be_within_delta 0, 1
      end

      it "logs debug information for each queue being collected" do
        use_config log_level: :debug do
          Delayable.set(queue: "default").perform_later

          subject.collect

          _(log_string).must_match %r{good_job-qt.default=\d+ms good_job-qd.default=1}
          _(log_string).wont_match %r{good_job-busy}
        end
      end

      it "tracks busy jobs when the configuration is enabled" do
        use_adapter_config :good_job, track_busy_jobs: true do
          Delayable.set(queue: "default").perform_later
          metrics = nil
          ::GoodJob::JobPerformer.new("default").next do |execution|
            # Support GoodJob v3 query/scope `GoodJob::Execution.running`, which filters by `performed_at`.
            # v4 scope `GoodJob::Job.running` joins with the advisory lock created by `JobPerformer#next` instead.
            execution.update!(performed_at: Time.now.utc)

            metrics = subject.collect
          end

          _(metrics.size).must_equal 4
          _(metrics[1].value).must_equal 0
          _(metrics[1].identifier).must_equal :qd
          _(metrics[2].value).must_equal 1
          _(metrics[2].queue_name).must_equal "default"
          _(metrics[2].identifier).must_equal :busy
          _(metrics[3].queue_name).must_equal "default"
          _(metrics[3].identifier).must_equal :bt
        end
      end

      it "tracks busy jobs without running extra queries" do
        Delayable.set(queue: "default").perform_later
        Delayable.set(queue: "default").perform_later
        ::GoodJob::Job.limit(1).update_all(performed_at: Time.now.utc)

        query_counts = [false, true].map { |track_busy_jobs|
          use_adapter_config :good_job, track_busy_jobs: track_busy_jobs do
            count_queries { GoodJob::MetricsCollector.new.collect }
          end
        }

        _(query_counts[1]).must_equal query_counts[0]
      end

      it "excludes busy jobs from latency when tracking busy jobs" do
        use_adapter_config :good_job, track_busy_jobs: true do
          # A job that has been running for an hour shouldn't count as waiting in the queue.
          hour_ago = Time.now.utc - 3600
          %w[default low].each do |queue|
            Delayable.set(queue: queue).perform_later
            ::GoodJob::Job.where(queue_name: queue).update_all(scheduled_at: hour_ago, created_at: hour_ago, performed_at: hour_ago)
          end
          Delayable.set(queue: "default").perform_later

          metrics = subject.collect.to_h { |m| [[m.queue_name, m.identifier], m.value] }

          _(metrics[["default", :qt]]).must_be :<, 1000
          _(metrics[["default", :qd]]).must_equal 1
          _(metrics[["default", :busy]]).must_equal 1
          _(metrics[["low", :qt]]).must_equal 0
          _(metrics[["low", :qd]]).must_equal 0
          _(metrics[["low", :busy]]).must_equal 1
        end
      end

      it "reports how long the longest-running job in each queue has been running" do
        use_adapter_config :good_job, track_busy_jobs: true do
          now = Time.at(Time.now.to_i).utc
          {"default" => [600, 60], "low" => [30]}.each do |queue, seconds_ago_list|
            seconds_ago_list.each do |seconds_ago|
              Delayable.set(queue: queue).perform_later
              ::GoodJob::Job.where(queue_name: queue, performed_at: nil).update_all(performed_at: now - seconds_ago)
            end
          end
          # Waiting and finished jobs don't count as running.
          Delayable.set(queue: "high").perform_later
          Delayable.set(queue: "high").perform_later
          ::GoodJob::Job.where(queue_name: "high").limit(1).update_all(performed_at: now - 900, finished_at: now - 800)

          metrics = freeze_time(now) { subject.collect }.to_h { |m| [[m.queue_name, m.identifier], m.value] }

          _(metrics[["default", :bt]]).must_equal 600_000
          _(metrics[["low", :bt]]).must_equal 30_000
          _(metrics[["high", :bt]]).must_equal 0
        end
      end

      it "logs debug information about busy jobs being collected" do
        use_config log_level: :debug do
          use_adapter_config :good_job, track_busy_jobs: true do
            Delayable.set(queue: "default").perform_later
            ::GoodJob::JobPerformer.new("default").next do |execution|
              # Support GoodJob v3 query/scope `GoodJob::Execution.running`, which filters by `performed_at`.
              # v4 scope `GoodJob::Job.running` joins with the advisory lock created by `JobPerformer#next` instead.
              execution.update!(performed_at: Time.now.utc)

              subject.collect
            end

            _(log_string).must_match %r{good_job-qt.default=.+ good_job-qd.default=0 good_job-busy.default=1 good_job-bt.default=\d+ms}
          end
        end
      end

      it "filters queues matching UUID format by default, to prevent reporting for dynamically generated queues" do
        %W[low-#{SecureRandom.uuid} default #{SecureRandom.uuid}-high].each { |queue|
          Delayable.set(queue: queue).perform_later
        }

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
      end

      it "filters queues to collect metrics from based on the configured queue filter proc, overriding the default UUID filter" do
        use_adapter_config :good_job, queue_filter: ->(queue_name) { queue_name.start_with? "low" } do
          %W[low default high low-#{SecureRandom.uuid}].each { |queue|
            Delayable.set(queue: queue).perform_later
          }

          metrics = subject.collect

          queue_names = metrics.map(&:queue_name).uniq.sort
          _(queue_names.size).must_equal 2
          _(queue_names[0]).must_equal "low"
          _(queue_names[1]).must_be :start_with?, "low-"
        end
      end

      it "collects metrics only from the configured queues if the configuration is present, ignoring the queue filter" do
        use_adapter_config :good_job, queues: %w[low ultra], queue_filter: ->(queue_name) { queue_name != "low" } do
          %w[low default high].each { |queue| Delayable.set(queue: queue).perform_later }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low ultra ultra]
        end
      end

      it "collects metrics up to the configured number of max queues, sorting by length of the queue name" do
        use_adapter_config :good_job, max_queues: 2 do
          %w[low default high].each { |queue| Delayable.set(queue: queue).perform_later }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low high high]
          _(log_string).must_match %r{GoodJob metrics reporting only 2 queues max, skipping the rest \(1\)}
        end
      end
    end
  end
end
