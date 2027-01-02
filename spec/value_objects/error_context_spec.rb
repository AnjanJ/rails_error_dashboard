# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::ValueObjects::ErrorContext do
  describe '#initialize' do
    context 'with HTTP request context' do
      let(:user) { double('User', id: 123) }
      let(:request) do
        double('Request',
          fullpath: '/users/123',
          params: ActionController::Parameters.new(id: 123, controller: 'users', action: 'show'),
          user_agent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X)',
          remote_ip: '192.168.1.1',
          request_id: 'req-abc-123',
          session: double('Session', id: 'sess-xyz-456'),
          method: 'POST',
          host: 'example.com',
          content_type: 'application/json',
          env: { "rails_error_dashboard.request_start" => Time.now.to_f - 0.150 }
        )
      end
      let(:context) { { current_user: user, request: request } }

      subject { described_class.new(context) }

      it 'extracts user_id' do
        expect(subject.user_id).to eq(123)
      end

      it 'builds request_url' do
        expect(subject.request_url).to eq('/users/123')
      end

      it 'extracts user_agent' do
        expect(subject.user_agent).to eq('Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X)')
      end

      it 'extracts ip_address' do
        expect(subject.ip_address).to eq('192.168.1.1')
      end

      it 'detects platform' do
        expect(subject.platform).to eq('iOS')
      end

      it 'extracts request params' do
        expect(subject.request_params).to be_a(String)
        params = JSON.parse(subject.request_params)
        expect(params['id']).to eq(123)
      end

      it 'extracts http_method' do
        expect(subject.http_method).to eq('POST')
      end

      it 'extracts hostname' do
        expect(subject.hostname).to eq('example.com')
      end

      it 'extracts content_type' do
        expect(subject.content_type).to eq('application/json')
      end

      it 'calculates request_duration_ms' do
        expect(subject.request_duration_ms).to be_a(Integer)
        expect(subject.request_duration_ms).to be_between(100, 300)
      end
    end

    context 'with background job context' do
      let(:job) do
        double('ActiveJob',
          class: double(name: 'TestJob', queue_adapter_name: 'async'),
          job_id: 'abc123',
          queue_name: 'default',
          arguments: [ 1, 2, 3 ],
          executions: 1
        )
      end
      let(:context) { { job: job } }

      subject { described_class.new(context) }

      it 'builds request_url for job' do
        expect(subject.request_url).to include('Background Job')
      end

      it 'extracts job params' do
        expect(subject.request_params).to be_a(String)
        params = JSON.parse(subject.request_params)
        expect(params['job_class']).to eq('TestJob')
        expect(params['queue']).to eq('default')
      end

      # Any adapter, not only Sidekiq (hardening-1-0-rc2/REQ-186, M8).
      it 'names Active Job and its adapter as the user agent (hardening-1-0-rc2/REQ-186)' do
        expect(subject.user_agent).to eq('Active Job (async)')
      end

      it 'names Active Job alone when its adapter is unknown (hardening-1-0-rc2/REQ-186)' do
        allow(job.class).to receive(:queue_adapter_name).and_raise(NoMethodError)
        expect(subject.user_agent).to eq('Active Job')
      end

      it 'sets ip_address as background_job' do
        expect(subject.ip_address).to eq('background_job')
      end

      it 'detects platform as API' do
        expect(subject.platform).to eq('API')
      end

      # What to_json would write of a record: every column.
      describe 'its arguments (hardening-1-0-rc2/REQ-189)' do
        let(:record) do
          Class.new do
            def initialize(id) = @id = id
            def to_global_id = @id ? URI("gid://shop/Customer/#{@id}") : raise(URI::GID::MissingModelIdError, 'no id')
            def as_json(*) = { 'phone' => '+1-555-010-4477' }
          end
        end

        before { stub_const('Customer', record) }

        def stored(*arguments)
          allow(job).to receive(:arguments).and_return(arguments)
          JSON.parse(described_class.new(context).request_params)['arguments']
        end

        it 'are references and plain data, which stays readable (hardening-1-0-rc2/REQ-189)' do
          time = Time.utc(2027, 1, 2, 3, 4, 5)
          plain = [ nil, true, false, 3, 1.5, BigDecimal('2.5'), 'invoice', :eu, time, time.in_time_zone('Tokyo'),
                    time.to_date, time.to_datetime, { region: :eu, 'lines' => [ { 7 => 'seven' } ] } ]

          expect(stored(*plain, Customer.new(1))).to eq(JSON.parse(plain.to_json) + [ 'gid://shop/Customer/1' ])
        end

        # None of these can hold a record's columns, so each stays readable.
        it 'keep a duration, a range of plain values and a class readable (hardening-1-0-rc2/REQ-189)' do
          from = Time.utc(2027, 1, 2)

          expect(stored(5.minutes, 1..3, 1...3, (from..), ('a'..'c'), Integer, RailsErrorDashboard::ErrorLog))
            .to eq([ 'PT5M', '1..3', '1...3', "#{from}..", 'a..c', 'Integer', 'RailsErrorDashboard::ErrorLog' ])
          versioned = Class.new do
            include Comparable
            attr_reader :n
            def initialize(n) = @n = n
            def <=>(other) = n <=> other.n
            def as_json(*) = { 'phone' => '+1-555-010-4477' }
          end
          expect(stored(versioned.new(1)..versioned.new(2))).to eq([ 'Range' ])
        end

        it 'are class names where there is no reference (hardening-1-0-rc2/REQ-189)' do
          stub_const('Address', Struct.new(:street))
          stub_const('Basket', Class.new { def initialize = @phone = '+1-555-010-4477' })

          expect(stored(Customer.new(nil), Address.new('12 Elm Street'), [ Basket.new ]))
            .to eq([ 'Customer', 'Address', [ 'Basket' ] ])
        end

        it 'hold no columns in a hash key (hardening-1-0-rc2/REQ-189)' do
          stub_const('Address', Struct.new(:street))

          expect(stored({ Customer.new(1) => 2, Address.new('12 Elm Street') => 3 }))
            .to eq([ { 'gid://shop/Customer/1' => 2, 'Address' => 3 } ])
        end

        it 'are cut where they nest too deep, or hold themselves (hardening-1-0-rc2/REQ-189)' do
          loop_of_records = [ Customer.new(1) ]
          loop_of_records << loop_of_records

          outer, inner = stored(loop_of_records).first

          expect(outer).to eq('gid://shop/Customer/1')
          expect(inner.flatten.uniq).to eq([ 'gid://shop/Customer/1', RailsErrorDashboard::Services::EncodingSanitizer::TOO_DEEP ])
        end

        it 'never fail the capture (hardening-1-0-rc2/REQ-189)' do
          stub_const('Broken', Class.new { def to_global_id = raise(NotImplementedError) })
          unreadable = RailsErrorDashboard::Services::EncodingSanitizer::UNREADABLE

          expect(stored(Broken.new, BasicObject.new, 'kept')).to eq([ 'Broken', unreadable, 'kept' ])
        end
      end
    end

    context 'with Sidekiq context' do
      let(:context) do
        {
          job_class: 'MyWorker',
          jid: 'xyz789',
          queue: 'urgent',
          retry_count: 2
        }
      end

      subject { described_class.new(context) }

      it 'builds request_url for Sidekiq' do
        expect(subject.request_url).to eq('Sidekiq: MyWorker')
      end

      it 'sets ip_address as sidekiq_worker' do
        expect(subject.ip_address).to eq('sidekiq_worker')
      end

      it 'has the job in the params, and Sidekiq as the user agent (hardening-1-0-rc2/REQ-190)' do
        expect(JSON.parse(subject.request_params))
          .to eq('job_class' => 'MyWorker', 'job_id' => 'xyz789', 'queue' => 'urgent', 'retry_count' => 2)
        expect(subject.user_agent).to eq('Sidekiq Worker')
      end

      # Active Job leaves its job in the context after perform_now.
      it 'is one job, not two, after it ran an Active Job job itself (hardening-1-0-rc2/REQ-190)' do
        job = double('ActiveJob', class: double(name: 'InnerJob'), job_id: 'inner', queue_name: 'low', arguments: [], executions: 1)
        both = described_class.new(context.merge(job: job))

        expect(both).to have_attributes(request_url: 'Sidekiq: MyWorker', ip_address: 'sidekiq_worker', request_id: 'xyz789')
        expect(JSON.parse(both.request_params)).to include('job_class' => 'MyWorker', 'job_id' => 'xyz789')
      end
    end

    # What a host adds to a capture's context.
    describe 'the params a host gives (hardening-1-0-rc2/REQ-203)' do
      def stored(context) = JSON.parse(described_class.new(context).request_params)

      before do
        stub_const('Customer', Class.new do
          def to_global_id = URI('gid://shop/Customer/1')
          def as_json(*) = { 'phone' => '+1-555-010-4477' }
        end)
      end

      %i[params additional_context metadata].each do |key|
        it "keep plain values in #{key} as they are (hardening-1-0-rc2/REQ-203)" do
          plain = { 'n' => 3, total: BigDecimal('2.5'), on: Time.utc(2027, 1, 2), ok: true, none: nil, tags: [ :a, { 'b' => 'c' } ] }

          expect(stored(key => plain)).to eq(JSON.parse(plain.to_json))
        end

        it "have a class name for a Struct in #{key} (hardening-1-0-rc2/REQ-203)" do
          stub_const('Address', Struct.new(:street))

          expect(stored(key => { to: Address.new('12 Elm Street') })).to eq('to' => 'Address')
        end

        it "have the values of ActionController::Parameters in #{key}, permitted or not (hardening-1-0-rc2/REQ-203)" do
          given = ActionController::Parameters.new(cart: { id: 7 }, buyer: Customer.new)
          values = { 'cart' => { 'id' => 7 }, 'buyer' => 'gid://shop/Customer/1' }

          expect(stored(key => given)).to eq(values)
          expect(stored(key => given.permit!)).to eq(values)
          expect(stored(key => { form: ActionController::Parameters.new(id: 7) })).to eq('form' => { 'id' => 7 })
        end
      end

      it 'are stored under their key when they are not a hash, and metadata is then dropped (hardening-1-0-rc2/REQ-203)' do
        expect(stored(params: Customer.new, additional_context: [ Customer.new, 2 ], metadata: Customer.new))
          .to eq('params' => 'gid://shop/Customer/1', 'additional_context' => [ 'gid://shop/Customer/1', 2 ])
      end

      it 'win over the job\'s and each other\'s, with each key once (hardening-1-0-rc2/REQ-203)' do
        json = described_class.new(job_class: 'MyWorker', jid: 'j1', queue: 'low', retry_count: 0,
          params: { queue: 'mine', step: 1 }, metadata: { 'step' => 2 }).request_params

        expect(JSON.parse(json)).to eq('job_class' => 'MyWorker', 'job_id' => 'j1', 'queue' => 'mine', 'retry_count' => 0, 'step' => 2)
        expect([ json.scan('"queue"').size, json.scan('"step"').size ]).to eq([ 1, 1 ])
      end

      it 'leave the request\'s own params as they are (hardening-1-0-rc2/REQ-203)' do
        file = Struct.new(:original_filename).new('invoice.pdf')
        env = Rack::MockRequest.env_for('/carts?id=7&controller=c&action=a')
        request = ActionDispatch::Request.new(env)
        request.params[:file] = file

        expect(stored(request: request)).to eq('id' => '7', 'file' => JSON.parse(file.to_json))
        expect(stored(request: request, params: { buyer: Customer.new }))
          .to eq('id' => '7', 'file' => JSON.parse(file.to_json), 'buyer' => 'gid://shop/Customer/1')
      end
    end

    context 'with minimal context' do
      let(:context) { {} }

      subject { described_class.new(context) }

      it 'uses defaults' do
        expect(subject.user_id).to be_nil
        expect(subject.request_url).to eq('Rails Application')
        expect(subject.user_agent).to eq('Rails Application')
        expect(subject.ip_address).to eq('application_layer')
        expect(subject.platform).to eq('API')
        expect(subject.http_method).to be_nil
        expect(subject.hostname).to be_nil
        expect(subject.content_type).to be_nil
        expect(subject.request_duration_ms).to be_nil
      end
    end

    context 'with pre-serialized request_params (async logging path)' do
      let(:context) do
        {
          request_url: '/users?name=XXX',
          request_params: '{"name":"XXX","player_id":"42"}',
          user_agent: 'Mozilla/5.0',
          ip_address: '10.0.0.1'
        }
      end

      subject { described_class.new(context) }

      it 'preserves pre-serialized request_params' do
        expect(subject.request_params).to eq('{"name":"XXX","player_id":"42"}')
      end

      it 'preserves other pre-serialized fields' do
        expect(subject.request_url).to eq('/users?name=XXX')
        expect(subject.user_agent).to eq('Mozilla/5.0')
        expect(subject.ip_address).to eq('10.0.0.1')
      end
    end

    context 'with custom source' do
      let(:context) { {} }
      let(:source) { 'Custom Service' }

      subject { described_class.new(context, source) }

      it 'uses source as request_url' do
        expect(subject.request_url).to eq('Custom Service')
      end
    end

    context 'with explicit enriched context (no request object)' do
      let(:context) do
        {
          http_method: 'DELETE',
          hostname: 'api.example.com',
          content_type: 'text/html',
          request_duration_ms: 250
        }
      end

      subject { described_class.new(context) }

      it 'extracts http_method from explicit context' do
        expect(subject.http_method).to eq('DELETE')
      end

      it 'extracts hostname from explicit context' do
        expect(subject.hostname).to eq('api.example.com')
      end

      it 'extracts content_type from explicit context' do
        expect(subject.content_type).to eq('text/html')
      end

      it 'extracts request_duration_ms from explicit context' do
        expect(subject.request_duration_ms).to eq(250)
      end
    end
  end

    context 'with CurrentAttributes auto-detection' do
      let(:context) { {} }
      subject { described_class.new(context) }

      context 'when Current.user is defined' do
        let(:current_user) { double('User', id: 789) }

        before do
          current_class = Class.new do
            def self.user; end
            def self.request_id; end
          end
          stub_const('Current', current_class)
          allow(Current).to receive(:user).and_return(current_user)
          allow(Current).to receive(:request_id).and_return('req-from-current')
        end

        it 'extracts user_id from CurrentAttributes' do
          expect(subject.user_id).to eq(789)
        end

        it 'extracts request_id from CurrentAttributes' do
          expect(subject.request_id).to eq('req-from-current')
        end
      end

      context 'when explicit context takes priority over CurrentAttributes' do
        let(:explicit_user) { double('User', id: 111) }
        let(:current_user) { double('User', id: 999) }
        let(:context) { { current_user: explicit_user } }

        before do
          current_class = Class.new do
            def self.user; end
          end
          stub_const('Current', current_class)
          allow(Current).to receive(:user).and_return(current_user)
        end

        it 'uses explicit user_id over CurrentAttributes' do
          expect(subject.user_id).to eq(111)
        end
      end

      context 'when Current.user is nil' do
        before do
          current_class = Class.new do
            def self.user; end
          end
          stub_const('Current', current_class)
          allow(Current).to receive(:user).and_return(nil)
        end

        it 'returns nil for user_id' do
          expect(subject.user_id).to be_nil
        end
      end

      context 'when Current does not define user' do
        before do
          stub_const('Current', Class.new)
        end

        it 'returns nil for user_id' do
          expect(subject.user_id).to be_nil
        end
      end

      context 'when Current is not defined' do
        it 'returns nil for user_id' do
          expect(subject.user_id).to be_nil
        end

        it 'returns nil for request_id' do
          expect(subject.request_id).to be_nil
        end
      end

      context 'when CurrentAttributes raises an error' do
        before do
          current_class = Class.new do
            def self.user
              raise "database connection lost"
            end
          end
          stub_const('Current', current_class)
        end

        it 'returns nil gracefully' do
          expect(subject.user_id).to be_nil
        end
      end
    end

  describe '#to_h' do
    let(:context) { { user_id: 456 } }
    subject { described_class.new(context) }

    it 'returns a hash with all attributes' do
      result = subject.to_h
      expect(result).to be_a(Hash)
      expect(result.keys).to contain_exactly(
        :user_id, :request_url, :request_params, :user_agent, :ip_address, :platform,
        :controller_name, :action_name, :request_id, :session_id, :http_method, :hostname,
        :content_type, :request_duration_ms, :environment,
        # Both must be in to_h, not only in the readers: LogError builds a
        # SECOND ErrorContext from this hash on the async path, so a key
        # missing here is dropped there.
        :occurred_at, :app_version
      )
    end

    it "survives a round trip: a context rebuilt from to_h keeps request/session IDs and environment" do
      original = described_class.new(
        { request_id: "req-42", session_id: "sess-42", environment: "staging", user_id: 1 }
      )
      rebuilt = described_class.new(original.to_h)

      expect(rebuilt.request_id).to eq("req-42")
      expect(rebuilt.session_id).to eq("sess-42")
      expect(rebuilt.environment).to eq("staging")
    end

    it "leaves environment nil when the caller gave none, so LogError resolves it from configuration" do
      expect(described_class.new({ user_id: 1 }).to_h[:environment]).to be_nil
    end
  end
end
