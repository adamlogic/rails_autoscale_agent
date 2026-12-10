# frozen_string_literal: true

require "test_helper"
require "judoscale/delayed_job/metrics_collector"

class Delayable
  def perform
  end
end

module Judoscale
  describe DelayedJob::MetricsCollector do
    subject { DelayedJob::MetricsCollector.new }

    # Busy jobs are tracked by default; tests that cover busy jobs turn it back on.
    before { Judoscale::Config.instance.delayed_job.track_busy_jobs = false }

    def clear_enqueued_jobs
      ActiveRecord::Base.connection.execute("DELETE FROM delayed_jobs")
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

      it "collects latency for each queue" do
        now = Time.now.utc

        freeze_time now - 0.15 do
          Delayable.new.delay(queue: "default").perform
        end

        metrics = freeze_time now do
          Delayable.new.delay(queue: "default").perform
          Delayable.new.delay(queue: "high").perform

          subject.collect
        end

        _(metrics.size).must_equal 4
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_be_within_delta 150, 1
        _(metrics[0].identifier).must_equal :qt
        _(metrics[1].queue_name).must_equal "default"
        _(metrics[1].value).must_equal 2
        _(metrics[1].identifier).must_equal :qd
        _(metrics[2].queue_name).must_equal "high"
        _(metrics[2].value).must_be_within_delta 0, 1
        _(metrics[2].identifier).must_equal :qt
        _(metrics[3].queue_name).must_equal "high"
        _(metrics[3].value).must_equal 1
        _(metrics[3].identifier).must_equal :qd
      end

      it "always collects for known queues" do
        metrics = subject.collect

        _(metrics).must_be :empty?

        Delayable.new.delay(queue: "default").perform

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"

        clear_enqueued_jobs
        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
      end

      it "ignores future jobs" do
        Delayable.new.delay(queue: "default", run_at: Time.now.utc + 10).perform

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "collects metrics for jobs without a queue name" do
        metrics = freeze_time do
          Delayable.new.delay.perform

          subject.collect
        end

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_be_within_delta 0, 1
      end

      it "logs debug information for each queue being collected" do
        use_config log_level: :debug do
          Delayable.new.delay(queue: "default").perform

          subject.collect

          _(log_string).must_match %r{delayed_job-qt.default=\d+ms delayed_job-qd.default=1}
          _(log_string).wont_match %r{delayed_job-busy}
        end
      end

      it "tracks busy jobs when the configuration is enabled" do
        use_adapter_config :delayed_job, track_busy_jobs: true do
          %w[default default high].each_with_index { |queue, index|
            Delayable.new.delay(queue: queue).perform
            # Create a new worker to simulate "reserving/locking" the next available job for running.
            # Setting a different name ensures each worker will lock a different job.
            Delayed::Worker.new.tap { |w| w.name = "dj_worker_#{index}" }.send(:reserve_job)
          }

          metrics = subject.collect

          metrics = metrics.to_h { |m| [[m.queue_name, m.identifier], m.value] }
          _(metrics.size).must_equal 8
          _(metrics[["default", :busy]]).must_equal 2
          _(metrics[["high", :busy]]).must_equal 1
        end
      end

      it "tracks busy jobs without running extra queries" do
        Delayable.new.delay(queue: "default").perform
        Delayable.new.delay(queue: "default").perform
        Delayed::Worker.new.send(:reserve_job)

        query_counts = [false, true].map { |track_busy_jobs|
          use_adapter_config :delayed_job, track_busy_jobs: track_busy_jobs do
            count_queries { DelayedJob::MetricsCollector.new.collect }
          end
        }

        _(query_counts[1]).must_equal query_counts[0]
      end

      it "excludes busy jobs from latency when tracking busy jobs" do
        use_adapter_config :delayed_job, track_busy_jobs: true do
          # A job that has been running for an hour shouldn't count as waiting in the queue.
          Delayable.new.delay(queue: "default", run_at: Time.now.utc - 3600).perform
          Delayed::Worker.new.send(:reserve_job)
          Delayable.new.delay(queue: "default").perform
          Delayable.new.delay(queue: "low", run_at: Time.now.utc - 3600).perform
          Delayed::Worker.new.tap { |w| w.name = "dj_worker_low" }.send(:reserve_job)

          metrics = subject.collect.to_h { |m| [[m.queue_name, m.identifier], m.value] }

          _(metrics[["default", :qt]]).must_be :<, 1000
          _(metrics[["default", :qd]]).must_equal 1
          _(metrics[["default", :busy]]).must_equal 1
          _(metrics[["low", :qt]]).must_equal 0
          _(metrics[["low", :qd]]).must_equal 0
          _(metrics[["low", :busy]]).must_equal 1
        end
      end

      it "reports how long the longest-running job in each queue has been running, ignoring stale locks" do
        use_adapter_config :delayed_job, track_busy_jobs: true do
          now = Time.at(Time.now.to_i).utc
          lock = ->(queue, seconds_ago, worker_name) {
            Delayable.new.delay(queue: queue).perform
            Delayed::Job.where(queue: queue, locked_at: nil).limit(1)
              .update_all(locked_at: now - seconds_ago, locked_by: worker_name)
          }
          lock.call("default", 600, "dj_worker_1")
          lock.call("default", 60, "dj_worker_2")
          lock.call("low", 30, "dj_worker_3")
          # A lock older than the max run time was left behind by a dead worker.
          lock.call("low", Delayed::Worker.max_run_time + 60, "dj_worker_dead")
          Delayable.new.delay(queue: "high").perform

          metrics = freeze_time(now) { subject.collect }.to_h { |m| [[m.queue_name, m.identifier], m.value] }

          _(metrics[["default", :busy]]).must_equal 2
          _(metrics[["default", :bt]]).must_equal 600_000
          _(metrics[["low", :busy]]).must_equal 1
          _(metrics[["low", :bt]]).must_equal 30_000
          _(metrics[["high", :bt]]).must_equal 0
        end
      end

      it "logs debug information about busy jobs being collected" do
        use_config log_level: :debug do
          use_adapter_config :delayed_job, track_busy_jobs: true do
            Delayable.new.delay(queue: "default").perform
            Delayed::Worker.new.send(:reserve_job)

            subject.collect

            _(log_string).must_match %r{delayed_job-qt.default=.+ delayed_job-qd.default=0 delayed_job-busy.default=1 delayed_job-bt.default=\d+ms}
          end
        end
      end

      it "filters queues matching UUID format by default, to prevent reporting for dynamically generated queues" do
        %W[low-#{SecureRandom.uuid} default #{SecureRandom.uuid}-high].each { |queue|
          Delayable.new.delay(queue: queue).perform
        }

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
      end

      it "filters queues to collect metrics from based on the configured queue filter proc, overriding the default UUID filter" do
        use_adapter_config :delayed_job, queue_filter: ->(queue_name) { queue_name.start_with? "low" } do
          %W[low default high low-#{SecureRandom.uuid}].each { |queue|
            Delayable.new.delay(queue: queue).perform
          }

          metrics = subject.collect

          _(metrics.size).must_equal 4
          _(metrics[0].queue_name).must_equal "low"
          _(metrics[2].queue_name).must_be :start_with?, "low-"
        end
      end

      it "collects metrics only from the configured queues if the configuration is present, ignoring the queue filter" do
        use_adapter_config :delayed_job, queues: %w[low ultra], queue_filter: ->(queue_name) { queue_name != "low" } do
          %w[low default high].each { |queue| Delayable.new.delay(queue: queue).perform }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low ultra ultra]
        end
      end

      it "collects metrics up to the configured number of max queues, sorting by length of the queue name" do
        use_adapter_config :delayed_job, max_queues: 2 do
          %w[low default high].each { |queue| Delayable.new.delay(queue: queue).perform }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low high high]
          _(log_string).must_match %r{DelayedJob metrics reporting only 2 queues max, skipping the rest \(1\)}
        end
      end
    end
  end
end
