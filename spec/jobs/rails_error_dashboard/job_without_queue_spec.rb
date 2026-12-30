# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-150. The jobs' parent in a host without Active Job.
# spec/integration/host_without_active_job_spec.rb runs RED's own jobs on it, in
# such a host.
RSpec.describe RailsErrorDashboard::JobWithoutQueue do
  let(:performed) { [] }
  let(:job_class) do
    log = performed
    Class.new(described_class) do
      queue_as :error_notifications
      retry_on StandardError, wait: :polynomially_longer, attempts: 3
      discard_on ActiveRecord::RecordNotFound
      define_method(:perform) do |id, times: 1|
        raise NotImplementedError, "no scheduler" if id == :script_error
        raise ArgumentError, "bad id" if id == :bad

        log << [ id, times, executions ]
      end
    end
  end

  before do
    stub_const("ProbeJob", job_class)
    RailsErrorDashboard::Services::CaptureFailureLog.reset!
  end

  it "runs the job where it is enqueued, once, with its arguments" do
    job = ProbeJob.perform_later(7, times: 2)

    expect(performed).to eq([ [ 7, 2, 1 ] ])
    expect(RailsErrorDashboard::ApplicationJob.enqueued?(job)).to be(true)
    expect(job).to have_attributes(arguments: [ 7, { times: 2 } ], job_id: a_string_matching(/\A\h{8}-/))
  end

  it "never raises from perform_later: one line, and the job says it wasn't taken" do
    lines = []
    allow(RailsErrorDashboard::Logger).to receive(:enabled?).and_return(true)
    allow(RailsErrorDashboard::Logger).to receive(:error) { |line| lines << line }

    jobs = [ :bad, :script_error ].map { |id| ProbeJob.perform_later(id) }

    expect(jobs.map { |job| RailsErrorDashboard::ApplicationJob.enqueued?(job) }).to eq([ false, false ])
    expect(RailsErrorDashboard::ApplicationJob.enqueue_failure_reason(jobs.first)).to eq("bad id")
    expect(lines.grep(/Capture failure in ProbeJob/)).to contain_exactly(
      a_string_including("ArgumentError", jobs.first.job_id), a_string_including("NotImplementedError", jobs.last.job_id)
    )
  end

  it "leaves perform_now's error to its caller, as Active Job does" do
    expect { ProbeJob.perform_now(:bad) }.to raise_error(ArgumentError, "bad id")
  end

  it "keeps each job's queue name, and names no adapter" do
    expect(ProbeJob.queue_name).to eq("error_notifications")
    expect(described_class.queue_name).to eq("default")
    expect(described_class.queue_adapter_name).to eq("none")
  end
end
