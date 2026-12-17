# frozen_string_literal: true

module Dynflow
  module Connectors
    class Database < Abstract
      class PostgresListerner
        # Seconds to wait before listening again after the connection used
        # for LISTEN failed
        RETRY_INTERVAL = 5

        def initialize(core, world_id, db, logger = nil, retry_interval: RETRY_INTERVAL)
          @core           = core
          @db             = db
          @world_id       = world_id
          @logger         = logger
          @retry_interval = retry_interval
          @started        = Concurrent::AtomicReference.new
        end

        def self.notify_supported?(db)
          db.class.name == "Sequel::Postgres::Database"
        end

        def started?
          @started.get
        end

        def start
          @started.set true
          @thread = Thread.new do
            while started?
              begin
                listen
              rescue StandardError => e
                break unless started?

                # Without this thread the world only notices new envelopes on
                # the periodic inbox check, so don't let a dropped connection
                # (database restart, failover, network or pooler timeout)
                # end it: listen again, and catch up on what was missed.
                @logger&.error("Listening for envelopes failed, retrying in #{@retry_interval}s: #{e.class}: #{e.message}")
                sleep @retry_interval
                @core << :check_inbox if started?
              end
            end
          end
        end

        def listen
          @db.listen("world:#{@world_id}", :loop => true) do
            if started?
              @core << :check_inbox
            else
              break # the listener is stopped: don't continue listening
            end
          end
        end

        def notify(world_id)
          @db.notify("world:#{world_id}")
        end

        def stop
          @started.set false
          notify(@world_id)
        end
      end

      class Core < Actor
        attr_reader :polling_interval

        def initialize(connector, polling_interval)
          @connector = connector
          @world = nil
          @executor_round_robin = RoundRobin.new
          @stopped = false
          @polling_interval = polling_interval
        end

        def stopped?
          !!@stopped
        end

        def start_listening(world)
          @world = world
          @stopped = false
          postgres_listen_start
          self << :periodic_check_inbox
        end

        def stop_receiving_new_work
          @world.coordinator.deactivate_world(@world.registered_world)
        end

        def stop_listening
          @stopped = true
          postgres_listen_stop
        end

        def periodic_check_inbox
          self << :check_inbox
          @world.clock.ping(self, polling_interval, :periodic_check_inbox) unless @stopped
        end

        def check_inbox
          return unless @world
          receive_envelopes
        end

        def handle_envelope(envelope)
          world_id = find_receiver(envelope)
          if world_id == @world.id
            if @stopped
              log(Logger::ERROR, "Envelope #{envelope} received for stopped world")
            else
              @connector.receive(@world, envelope)
            end
          else
            send_envelope(update_receiver_id(envelope, world_id))
          end
        end

        private

        def postgres_listen_start
          if PostgresListerner.notify_supported?(@world.persistence.adapter.db)
            @postgres_listener ||= PostgresListerner.new(self, @world.id, @world.persistence.adapter.db, @world.logger)
            @postgres_listener.start unless @postgres_listener.started?
          end
        end

        def postgres_listen_stop
          @postgres_listener.stop if @postgres_listener
        end

        def receive_envelopes
          @world.persistence.pull_envelopes(@world.id).each do |envelope|
            self.tell([:handle_envelope, envelope])
          end
        rescue => e
          log(Logger::ERROR, "Receiving envelopes failed on #{e}")
        end

        def send_envelope(envelope)
          @world.persistence.push_envelope(envelope)
          if @postgres_listener
            @postgres_listener.notify(envelope.receiver_id)
          end
        rescue => e
          log(Logger::ERROR, "Sending envelope failed on #{e}")
        end

        def update_receiver_id(envelope, new_receiver_id)
          Dispatcher::Envelope[envelope.request_id, envelope.sender_id, new_receiver_id, envelope.message]
        end

        def find_receiver(envelope)
          if Dispatcher::AnyExecutor === envelope.receiver_id
            any_executor.id
          else
            envelope.receiver_id
          end
        end

        def any_executor
          @executor_round_robin.data = @world.coordinator.find_worlds(true)
          @executor_round_robin.next or raise Dynflow::Error, "No executor available"
        end
      end

      def initialize(world = nil, polling_interval = nil)
        polling_interval ||= begin
                               if world && PostgresListerner.notify_supported?(world.persistence.adapter.db)
                                 30 # when the notify is supported, we don't need that much polling
                               else
                                 1
                               end
                             end
        @core = Core.spawn('connector-database-core', self, polling_interval)
        start_listening(world) if world
      end

      def start_listening(world)
        @core.ask([:start_listening, world])
      end

      def stop_receiving_new_work(_, timeout = nil)
        @core.ask(:stop_receiving_new_work).wait(timeout)
      end

      def stop_listening(_, timeout = nil)
        @core.ask(:stop_listening).then { @core.ask(:terminate!) }.wait(timeout)
      end

      def send(envelope)
        Telemetry.with_instance { |t| t.increment_counter(:dynflow_connector_envelopes, 1, :world => envelope.sender_id, :direction => 'outgoing') }
        @core.ask([:handle_envelope, envelope])
      end

      def prune_undeliverable_envelopes(world)
        world.persistence.prune_undeliverable_envelopes
      end
    end
  end
end
