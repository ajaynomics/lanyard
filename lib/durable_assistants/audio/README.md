`phone-goodbye.pcm` is a fixed, stock synthetic goodbye, not a caller recording
or the agent's speaking voice. GPT-Live takes raw 24 kHz mono PCM16
little-endian, with no container header. There is no synthesis at call time.

Generated offline with eSpeak NG 1.52.0 and FFmpeg:

```sh
espeak-ng --stdout -v en-us -s 155 'Goodbye.' |
  ffmpeg -hide_banner -loglevel error -nostdin -i pipe:0 \
    -c:a pcm_s16le -f s16le -ac 1 -ar 24000 phone-goodbye.pcm
```
