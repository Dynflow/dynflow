# frozen_string_literal: true

require_relative 'test_helper'

module Dynflow
  module ConnectorsDatabaseTest
    class CollectingLogger
      attr_reader :errors

      def initialize
        @errors = Queue.new
      end

      def error(message)
        @errors << message
      end
    end

    describe Connectors::Database::PostgresListerner do
      # Stands in for a Sequel::Postgres::Database: the first listen fails
      # like a dropped connection, the next ones wait for notifications.
      class FlakyDb
        attr_reader :listen_calls

        def initialize(failures)
          @failures = failures
          @listen_calls = Concurrent::AtomicFixnum.new
          @notifications = Queue.new
        end

        def listen(_channel, options)
          raise ArgumentError unless options[:loop]

          @listen_calls.increment
          if @failures.positive?
            @failures -= 1
            raise ::Sequel::DatabaseDisconnectError, 'PG::UnableToSend: no connection to the server'
          end
          loop { yield @notifications.pop }
        end

        def notify(channel)
          @notifications << channel
        end
      end

      let(:core) { Queue.new }
      let(:listener_logger) { CollectingLogger.new }

      def wait_for(timeout = 5)
        Timeout.timeout(timeout) { sleep 0.01 until yield }
      end

      def next_message
        Timeout.timeout(5) { core.pop }
      end

      it 'listens again after the connection drops' do
        db = FlakyDb.new(1)
        listener = Connectors::Database::PostgresListerner.new(core, 'world-id', db, listener_logger, retry_interval: 0.01)
        listener.start
        # catching up on what was missed while not listening
        _(next_message).must_equal :check_inbox
        _(listener_logger.errors.pop).must_match(/Listening for envelopes failed.*DatabaseDisconnectError/)
        wait_for { db.listen_calls.value == 2 }
        db.notify('world:world-id')
        _(next_message).must_equal :check_inbox
      ensure
        listener&.stop
      end

      it 'stops listening when stopped' do
        db = FlakyDb.new(0)
        listener = Connectors::Database::PostgresListerner.new(core, 'world-id', db, listener_logger, retry_interval: 0.01)
        listener.start
        wait_for { db.listen_calls.value == 1 }
        listener.stop
        _(listener.instance_variable_get(:@thread).join(5)).wont_be_nil
        _(core).must_be :empty?
        _(listener_logger.errors).must_be :empty?
        _(db.listen_calls.value).must_equal 1
      end

      describe 'with PostgreSQL' do
        let(:db) { WorldFactory.persistence_adapter.db }
        let(:world_id) { SecureRandom.uuid }

        def listen_backends
          db["SELECT pid FROM pg_stat_activity WHERE query = ?", %(LISTEN "world:#{world_id}")].map(:pid)
        end

        it 'listens again after its backend is terminated' do
          skip 'needs PostgreSQL' unless Connectors::Database::PostgresListerner.notify_supported?(db)

          listener = Connectors::Database::PostgresListerner.new(core, world_id, db, listener_logger, retry_interval: 0.1)
          listener.start
          wait_for { listen_backends.size == 1 }
          old_backend = listen_backends.first
          db.get(Sequel.function(:pg_terminate_backend, old_backend))

          _(listener_logger.errors.pop).must_match(/Listening for envelopes failed/)
          wait_for { listen_backends.size == 1 && listen_backends.first != old_backend }
          core.clear
          listener.notify(world_id)
          _(next_message).must_equal :check_inbox
        ensure
          listener&.stop
        end
      end
    end
  end
end
