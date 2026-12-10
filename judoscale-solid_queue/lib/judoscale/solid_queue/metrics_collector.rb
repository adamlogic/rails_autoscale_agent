# frozen_string_literal: true

require "judoscale/job_metrics_collector"
require "judoscale/job_metrics_collector/active_record_helper"
require "judoscale/metric"

module Judoscale
  module SolidQueue
    class MetricsCollector < Judoscale::JobMetricsCollector
      include ActiveRecordHelper

      def self.adapter_config
        Judoscale::Config.instance.solid_queue
      end

      def self.collect?(config)
        super && ActiveRecordHelper.table_exists_for_model?(::SolidQueue::Job)
      end

      def collect
        metrics = []
        time = Time.now.utc

        if queues.empty?
          self.queues |= run_silently { ::SolidQueue::Job.distinct.pluck(:queue_name) }
        end

        # Running workers register the queues they process, which lets us report on queues
        # that haven't had any jobs yet. Wildcards like "*" or "prefix*" can't be resolved
        # to queue names, so we skip them.
        worker_queues = run_silently do
          ::SolidQueue::Process.where(kind: "Worker").pluck(:metadata).flat_map { |metadata|
            metadata["queues"].to_s.split(",").map(&:strip)
          }
        end
        self.queues |= worker_queues.reject { |queue| queue.empty? || queue.include?("*") }

        ready_rows = run_silently do
          ::SolidQueue::ReadyExecution.group(:queue_name)
            .pluck(:queue_name, ::SolidQueue::ReadyExecution.arel_table[:created_at].minimum, Arel.star.count)
        end
        oldest_execution_time_by_queue = ready_rows.to_h { |queue, created_at, _| [queue, created_at] }
        depth_by_queue = ready_rows.to_h { |queue, _, depth| [queue, depth] }
        self.queues |= oldest_execution_time_by_queue.keys

        if track_busy_jobs?
          busy_rows = run_silently do
            ::SolidQueue::Job.joins(:claimed_execution).group(:queue_name)
              .pluck(:queue_name, Arel.star.count, ::SolidQueue::ClaimedExecution.arel_table[:created_at].minimum)
          end
          busy_count_by_queue = busy_rows.to_h { |queue, busy_count, _| [queue, busy_count] }
          oldest_claimed_at_by_queue = busy_rows.to_h { |queue, _, claimed_at| [queue, claimed_at] }
          self.queues |= busy_count_by_queue.keys
        end

        queues.each do |queue|
          run_at = oldest_execution_time_by_queue[queue]
          latency_ms = run_at ? ((time - run_at) * 1000).ceil : 0
          latency_ms = 0 if latency_ms < 0

          metrics.push Metric.new(:qt, latency_ms, time, queue)
          metrics.push Metric.new(:qd, depth_by_queue[queue] || 0, time, queue)

          if track_busy_jobs?
            busy_count = busy_count_by_queue[queue] || 0
            metrics.push Metric.new(:busy, busy_count, time, queue)

            claimed_at = oldest_claimed_at_by_queue[queue]
            busy_time_ms = claimed_at ? ((time - claimed_at) * 1000).ceil : 0
            busy_time_ms = 0 if busy_time_ms < 0
            metrics.push Metric.new(:bt, busy_time_ms, time, queue)
          end
        end

        log_collection(metrics)
        metrics
      end
    end
  end
end
