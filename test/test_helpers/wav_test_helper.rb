# A short, real WAV (8 kHz, 16-bit mono PCM): what the call bridge posts for a call's audio.
module WavTestHelper
  def wav(samples = "\x01\x00\x02\x00" * 8)
    data = samples.b
    format = [ "fmt ", 16, 1, 1, 8_000, 16_000, 2, 16 ].pack("a4VvvVVvv")
    "RIFF".b + [ 4 + format.bytesize + 8 + data.bytesize ].pack("V") + "WAVE".b + format + "data".b + [ data.bytesize ].pack("V") + data
  end
end
