# A placed call's audio (OutboundCall#audio), for its workspace's owner alone: anyone else
# finds nothing, as if there were no call (OwnedOutboundCall). It is sent from here, never cached, and never by
# Active Storage's links, which don't reach it (ReachableBlobs). A player that asks for part of it, as Safari's does
# to seek, gets that part, at most CHUNK at a time; a Range that isn't one is ignored, as HTTP says.
class OutboundCalls::RecordingsController < ApplicationController
  include OwnedOutboundCall

  CHUNK = 4.megabytes

  def show
    blob = owned_call&.audio&.blob
    return head :not_found unless blob
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Accept-Ranges"] = "bytes"
    ranges = Rack::Utils.get_byte_ranges(request.headers["Range"], blob.byte_size) if request.headers["Range"].present?
    return send_whole(blob) if ranges.nil?
    return send_part(blob, ranges.sole) if ranges.one?
    response.headers["Content-Range"] = "bytes */#{blob.byte_size}"
    head :range_not_satisfiable
  end

  private
    def send_whole(blob)
      response.headers["Content-Type"] = "audio/wav"
      response.headers["Content-Disposition"] = ActionDispatch::Http::ContentDisposition.format(disposition: "inline", filename: "call.wav")
      response.headers["Content-Length"] = blob.byte_size.to_s
      self.response_body = Enumerator.new { |out| blob.download { out << it } }
    end

    def send_part(blob, range)
      range = range.begin..[ range.end, range.begin + CHUNK - 1 ].min
      response.headers["Content-Range"] = "bytes #{range.begin}-#{range.end}/#{blob.byte_size}"
      send_data blob.download_chunk(range), type: "audio/wav", disposition: "inline", filename: "call.wav", status: :partial_content
    end
end
