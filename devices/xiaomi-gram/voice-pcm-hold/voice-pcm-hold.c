/*
 * voice-pcm-hold: open and prepare a q6voice PCM (playback + capture)
 * and hold it until SIGTERM/SIGINT (open + prepare, like q6voiced). The q6voice DAI has no data buffer (the
 * call audio stays on the ADSP), so aplay/arecord fail on the first write;
 * this does what postmarketOS' q6voiced does with tinyalsa.
 *
 *   voice-pcm-hold hw:0,6
 */
#include <alsa/asoundlib.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

static volatile sig_atomic_t stop;
static void on_signal(int sig) { (void)sig; stop = 1; }

static snd_pcm_t *open_prepare(const char *dev, snd_pcm_stream_t dir)
{
	snd_pcm_t *pcm;
	int err;

	/* Same as q6voiced: open + set_params + prepare, no start (the DAI has
	 * no buffer; starting it only xruns). Opening starts the voice session. */
	if ((err = snd_pcm_open(&pcm, dev, dir, SND_PCM_NONBLOCK)) < 0 ||
	    (err = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16_LE,
				      SND_PCM_ACCESS_RW_INTERLEAVED, 1, 8000, 0,
				      500000)) < 0 ||
	    (err = snd_pcm_prepare(pcm)) < 0) {
		fprintf(stderr, "%s %s: %s\n", dev,
			dir == SND_PCM_STREAM_PLAYBACK ? "rx" : "tx",
			snd_strerror(err));
		return NULL;
	}
	return pcm;
}

int main(int argc, char **argv)
{
	const char *dev = argc > 1 ? argv[1] : "hw:0,6";
	snd_pcm_t *rx, *tx;

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);

	tx = open_prepare(dev, SND_PCM_STREAM_CAPTURE);	/* tx first, like q6voiced */
	rx = open_prepare(dev, SND_PCM_STREAM_PLAYBACK);
	if (!rx || !tx)
		return 1;
	fprintf(stderr, "voice PCM %s started\n", dev);
	while (!stop)
		pause();
	snd_pcm_close(tx);
	snd_pcm_close(rx);
	fprintf(stderr, "voice PCM %s closed\n", dev);
	return 0;
}
