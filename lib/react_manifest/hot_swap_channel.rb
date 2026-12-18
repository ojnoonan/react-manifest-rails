module ReactManifest
  # Development only, loaded by the railtie when the app has ActionCable. Same contract as GET /changes with and
  # without ?since=, then every HotSwap.push arrives on the stream.
  class HotSwapChannel < ActionCable::Channel::Base
    def subscribed
      stream_from HotSwap::STREAM
      seq, events = params[:since].is_a?(Integer) ? HotSwap.since(params[:since], timeout: 0) : [HotSwap.seq, []]
      transmit({ seq: seq, events: events })
    end
  end
end
