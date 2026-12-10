# frozen_string_literal: true

require "test_helper"
require "judoscale/solid_queue/metrics_collector"

class DelayableWithoutRetry < ActiveJob::Base
  def perform(succeed = true)
    raise "boom" unless succeed
  end
end

class Delayable < DelayableWithoutRetry
  retry_on StandardError
end

module Judoscale
  describe SolidQueue::MetricsCollector do
    subject { SolidQueue::MetricsCollector.new }

    # Busy jobs are tracked by default; tests that cover busy jobs turn it back on.
    before { Judoscale::Config.instance.solid_queue.track_busy_jobs = false }

    def clear_enqueued_jobs
      ::SolidQueue::Job.delete_all
      ::SolidQueue::ReadyExecution.delete_all
    end

    describe "#collect" do
      after {
        clear_enqueued_jobs
        ::SolidQueue::Process.delete_all
        subject.clear_queues
      }

      it "collects for queues processed by running workers, even before any jobs are enqueued" do
        register_worker = ->(queues) {
          ::SolidQueue::Process.register(kind: "Worker", pid: 1, hostname: "test", name: "worker-#{queues}", metadata: {queues: queues})
        }
        register_worker.call("default")
        register_worker.call("memory_hog, low,background*,*")
        ::SolidQueue::Process.register(kind: "Dispatcher", pid: 1, hostname: "test", name: "dispatcher", metadata: {queues: "dispatcher_queue"})

        metrics = subject.collect

        _(metrics.map(&:queue_name).uniq.sort).must_equal %w[default low memory_hog]
        _(metrics.map(&:value)).must_equal [0, 0, 0, 0, 0, 0]
      end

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

        ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42).each(&:perform)
        _(::SolidQueue::Job.finished.count).must_equal 1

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

      it "ignores claimed jobs being processed" do
        freeze_time Time.now - 1 do
          Delayable.set(queue: "default").perform_later
        end

        ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42)
        _(::SolidQueue::ClaimedExecution.count).must_equal 1

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "ignores failed jobs waiting on retry (re-scheduled via Active Job)" do
        freeze_time Time.now - 1 do
          Delayable.set(queue: "default").perform_later(false)
        end

        ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42).each(&:perform)
        _(::SolidQueue::ScheduledExecution.count).must_equal 1

        metrics = subject.collect

        _(metrics.size).must_equal 2
        _(metrics[0].queue_name).must_equal "default"
        _(metrics[0].value).must_equal 0
        _(metrics[1].identifier).must_equal :qd
        _(metrics[1].value).must_equal 0
      end

      it "ignores failed jobs" do
        freeze_time Time.now - 1 do
          DelayableWithoutRetry.set(queue: "default").perform_later(false)
        end

        begin
          ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42).each(&:perform)
        rescue RuntimeError => e
          _(e.message).must_equal "boom"
        end

        _(::SolidQueue::FailedExecution.count).must_equal 1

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

          _(log_string).must_match %r{solid_queue-qt.default=\d+ms solid_queue-qd.default=1}
          _(log_string).wont_match %r{solid_queue-busy}
        end
      end

      it "tracks busy jobs when the configuration is enabled" do
        use_adapter_config :solid_queue, track_busy_jobs: true do
          Delayable.set(queue: "default").perform_later

          ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42)

          metrics = subject.collect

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

      it "reports how long the longest-running job in each queue has been running" do
        use_adapter_config :solid_queue, track_busy_jobs: true do
          now = Time.at(Time.now.to_i).utc
          {"default" => [600, 60], "low" => [30]}.each do |queue, seconds_ago_list|
            seconds_ago_list.each do |seconds_ago|
              Delayable.set(queue: queue).perform_later
              ::SolidQueue::ReadyExecution.claim([queue], 1, 42)
              ::SolidQueue::ClaimedExecution.where(created_at: (now - 10)..).update_all(created_at: now - seconds_ago)
            end
          end
          Delayable.set(queue: "high").perform_later

          metrics = freeze_time(now) { subject.collect }.to_h { |m| [[m.queue_name, m.identifier], m.value] }

          _(metrics[["default", :bt]]).must_equal 600_000
          _(metrics[["low", :bt]]).must_equal 30_000
          _(metrics[["high", :bt]]).must_equal 0
        end
      end

      it "logs debug information about busy jobs being collected" do
        use_config log_level: :debug do
          use_adapter_config :solid_queue, track_busy_jobs: true do
            Delayable.set(queue: "default").perform_later

            ::SolidQueue::ReadyExecution.claim(%w[default], 1, 42)

            subject.collect

            _(log_string).must_match %r{solid_queue-qt.default=.+ solid_queue-qd.default=0 solid_queue-busy.default=1 solid_queue-bt.default=\d+ms}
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
        use_adapter_config :solid_queue, queue_filter: ->(queue_name) { queue_name.start_with? "low" } do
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
        use_adapter_config :solid_queue, queues: %w[low ultra], queue_filter: ->(queue_name) { queue_name != "low" } do
          %w[low default high].each { |queue| Delayable.set(queue: queue).perform_later }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low ultra ultra]
        end
      end

      it "collects metrics up to the configured number of max queues, sorting by length of the queue name" do
        use_adapter_config :solid_queue, max_queues: 2 do
          %w[low default high].each { |queue| Delayable.set(queue: queue).perform_later }

          metrics = subject.collect

          _(metrics.map(&:queue_name)).must_equal %w[low low high high]
          _(log_string).must_match %r{SolidQueue metrics reporting only 2 queues max, skipping the rest \(1\)}
        end
      end
    end
  end
end
