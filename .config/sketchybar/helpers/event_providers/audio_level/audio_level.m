// Taps system audio output with a CoreAudio process tap and draws a live
// spectrum into a sketchybar graph item.
//
//   audio_level <graph-item-name> <event-name> <fps> <width-in-points>
//
// The x axis is FREQUENCY, not time. Bass sits on the left, treble on the right,
// and each section of the line ripples according to the energy in its own band,
// so a kick swells the left end while a hi-hat flickers the right. Nothing
// scrolls: every frame pushes a full `width` worth of points, which replaces the
// graph's entire ring buffer in place rather than shifting one sample in from
// the edge.
//
// The line itself is a carrier sine whose local amplitude is the (smoothed)
// spectrum, which is what makes it read as one continuous wire that bulges where
// there is energy and lies flat where there is none.

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <Accelerate/Accelerate.h>

#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <time.h>
#include <unistd.h>

#include "../sketchybar.h"

// -----------------------------------------------------------------------------
// Analysis parameters
// -----------------------------------------------------------------------------

// 2048 samples at 48kHz is a ~43ms window with ~23Hz bins: fine enough to
// separate a kick from a bassline, short enough that the line still feels live.
#define FFT_SIZE 2048
#define FFT_LOG2 11
#define FFT_BINS (FFT_SIZE / 2)

// Frequency resolution of the *display*. The FFT gives far more bins than this,
// but collapsing to a few dozen log-spaced bands is what produces distinct
// regions that bounce independently instead of per-pixel noise.
#define NUM_BANDS 48
static const double kFreqMin = 40.0;
static const double kFreqMax = 15000.0;

// Music has far more energy at the bottom, so without a tilt the bass end pins
// at full height and the treble end never moves. This lifts the high bands by
// kTiltDbPerOctave for every octave above the pivot.
static const float kTiltDbPerOctave = 3.0f;
static const float kTiltPivotHz = 250.0f;

// How many dB below the running reference counts as "flat". A wider window makes
// the line calmer and more selective; a narrower one makes everything twitch.
static const float kRangeDb = 45.0f;

// Per-band ballistics. Fast attack so a kick registers on the frame it lands,
// slower release so the bulge visibly falls away instead of strobing.
static const float kBandAttack = 0.55f;
static const float kBandRelease = 0.10f;

// The reference level the whole display is scaled against. It rises quickly to
// meet a loud passage but falls very slowly (~20s), so the scale stays put
// instead of constantly re-normalising - that constant re-normalising is what
// made the previous version feel hair-trigger.
static const float kReferenceAttack = 0.25f;
static const float kReferenceRelease = 0.0015f;
// Below this the signal is treated as silence and the line goes flat.
static const float kSilenceDb = -72.0f;

// Mid-range damping. The interesting movement in music lives at the two ends -
// kick and bass at the bottom, hats and air at the top - while the mids carry
// vocals, guitars and pads that are on more or less continuously. Leaving the
// mids at full sensitivity means the middle of the line is never still, which
// drowns out the ends. Everything between kBassEdgeHz and kTrebleEdgeHz is
// therefore scaled down and gamma-curved; outside that range nothing changes.
static const float kBassEdgeHz = 200.0f;
static const float kTrebleEdgeHz = 4000.0f;
// Height multiplier at the very centre of the mid range (1.0 = no damping).
static const float kMidSensitivity = 0.40f;
// Exponent applied to mid bands. Above 1.0 it suppresses small signals much more
// than large ones, so the mids still answer a genuinely loud passage but stop
// reacting to every little thing.
static const float kMidGamma = 2.2f;
// The treble end stays lively but is capped below the bass end, so a kick is
// always the tallest thing on the line.
static const float kTrebleSwing = 0.65f;
static const float kTrebleFadeHz = 6000.0f;

// Transient emphasis - the actual reason kicks now stand out. A kick and a
// sustained bassline occupy the SAME bands, so scoring a band purely on how much
// energy it holds makes the two look alike and the kick disappears into the
// bass. Each band therefore also carries fast/slow envelopes, and their
// difference (the onset) is scored separately from the sustained level.
//
// In the bass the onset dominates: a held bass note only reaches
// kSustainShareBass, leaving most of the height for the attack of a kick.
// Elsewhere the sustained level dominates, so pads and hats read normally.
static const float kBandFastAttack = 0.60f;
static const float kBandFastRelease = 0.12f;
static const float kBandSlowRate = 0.020f;
static const float kOnsetGain = 3.2f;
static const float kOnsetShareBass = 0.15f;
static const float kOnsetShareDefault = 0.35f;
static const float kSustainShareBass = 0.10f;
static const float kSustainShareDefault = 0.85f;
// Frequency by which a band stops counting as "bass" for the shares above.
static const float kBassFadeHz = 500.0f;

// Beat detection. This is deliberately NOT the same thing as the per-band onset
// above. That produces a continuous number, which is why the bass end used to
// look busy all the time and a kick had no headroom left to stand out in. This
// produces discrete *events*: spectral flux in a narrow kick band, compared
// against its own running average, with a refractory period so one kick cannot
// fire twice. Quiet between beats and full-scale on one, which is how the line
// gets calmer and punchier at the same time.
static const double kKickBandLoHz = 40.0;
static const double kKickBandHiHz = 120.0;
// Running mean of the flux, ~1s at 30fps.
static const float kFluxAvgRate = 0.03f;
// Flux must exceed that mean by this factor to count as a hit.
static const float kFluxThreshold = 1.55f;
// Minimum frames between two beats (~130ms at 30fps), so one kick fires once.
static const int kBeatRefractoryFrames = 4;
// Percussive fall of the kick gesture: ~0.07 after 13 frames, so about 430ms,
// staying near the top for ~100ms so the slam is actually visible at 30fps.
static const float kKickDecay = 0.80f;
// How much of the height a detected kick claims in the bass region.
static const float kBassSlamShare = 1.0f;
// How much everything else swells in sympathy, so the rhythm reads across the
// whole line rather than only in the left quarter.
static const float kWholeLinePulse = 0.35f;
// A kick also slows the bass carrier, turning the ripple into one big lobe -
// the same amplitude drawn as a single slow swell reads far more like a thump.
static const float kKickLobeNarrow = 0.5f;

// Shape of the carrier the envelope rides on. The ripple deliberately gets
// denser towards the treble end: a kick drawn as tight ripples reads as fuzz,
// whereas the same amplitude drawn as one slow swell reads as a thump. These are
// spatial rates in "cycles across the whole width", interpolated along x, so the
// line is a smooth chirp with no seam in the middle.
static const float kCarrierCyclesBass = 6.0f;
static const float kCarrierCyclesTreble = 24.0f;
static const float kCarrierDriftHz = 0.35f; // slow phase drift, so it shimmers
static const float kMaxSwing = 0.45f;       // max deflection either side of centre

// Envelope level above which we consider audio to be "playing".
static const float kActiveThreshold = 0.08f;
// How long the level must stay below the threshold before we report idle.
static const double kIdleDelaySeconds = 1.5;
// Coalescing delay after a default-output-device change, giving CoreAudio a
// moment to settle before we rebuild against the new device.
static const double kDeviceChangeDebounceSeconds = 0.3;
// How long the IO proc may go without delivering a single frame before the
// capture chain is assumed dead and rebuilt.
static const double kStallSeconds = 5.0;

#define LOG_PATH "/tmp/sketchybar_audio_level.log"
// Power of two so the index masks. Holds ~340ms at 48kHz, comfortably more than
// the FFT window plus a frame of jitter.
#define SAMPLE_RING 16384
#define SAMPLE_RING_MASK (SAMPLE_RING - 1)

// -----------------------------------------------------------------------------
// Logging - stdout from a sketchybar-spawned child is invisible, so a file is
// the only debugging surface we get.
// -----------------------------------------------------------------------------

static void log_msg(const char *fmt, ...) {
  FILE *file = fopen(LOG_PATH, "a");
  if (!file) return;

  time_t now = time(NULL);
  struct tm tm_now;
  localtime_r(&now, &tm_now);
  char stamp[32];
  strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tm_now);
  fprintf(file, "[%s] ", stamp);

  va_list args;
  va_start(args, fmt);
  vfprintf(file, fmt, args);
  va_end(args);

  fprintf(file, "\n");
  fclose(file);
}

// OSStatus values in CoreAudio are usually packed four-character codes, which
// are far easier to look up than the signed decimal spelling.
static void fourcc(OSStatus status, char out[8]) {
  uint32_t value = CFSwapInt32HostToBig((uint32_t)status);
  unsigned char *bytes = (unsigned char *)&value;
  bool printable = true;
  for (int i = 0; i < 4; ++i) {
    if (bytes[i] < 0x20 || bytes[i] > 0x7e) printable = false;
  }
  if (printable) {
    snprintf(out, 8, "'%c%c%c%c'", bytes[0], bytes[1], bytes[2], bytes[3]);
  } else {
    snprintf(out, 8, "%d", (int)status);
  }
}

// -----------------------------------------------------------------------------
// Sample ring. The realtime IO block only downmixes to mono and appends here;
// every bit of analysis happens on the pusher thread, which must never stall the
// audio callback.
// -----------------------------------------------------------------------------

static float g_samples[SAMPLE_RING];
static _Atomic uint64_t g_sample_write = 0;

// -----------------------------------------------------------------------------
// CoreAudio state
// -----------------------------------------------------------------------------

static AudioObjectID g_tap_id = kAudioObjectUnknown;
static AudioObjectID g_aggregate_id = kAudioObjectUnknown;
static AudioDeviceIOProcID g_io_proc_id = NULL;
static NSString *g_tap_uuid = nil;

// Guards setup/teardown, which the device-change listener and exit path can both
// reach. The IO block never takes it.
static pthread_mutex_t g_audio_lock = PTHREAD_MUTEX_INITIALIZER;

static _Atomic uint64_t g_io_callbacks = 0;
static _Atomic uint64_t g_io_frames = 0;
static _Atomic uint32_t g_sample_rate_hz = 48000;
// Set while a watchdog rebuild is queued, so a long stall queues only one.
static _Atomic bool g_rebuild_pending = false;

static volatile sig_atomic_t g_should_exit = 0;

static void handle_signal(int signal_number) {
  (void)signal_number;
  g_should_exit = 1;
}

// -----------------------------------------------------------------------------
// Device helpers
// -----------------------------------------------------------------------------

static NSString *default_output_uid(void) {
  AudioObjectPropertyAddress device_address = {
      kAudioHardwarePropertyDefaultSystemOutputDevice,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain};

  AudioObjectID device = kAudioObjectUnknown;
  UInt32 size = sizeof(device);
  OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
                                               &device_address, 0, NULL, &size,
                                               &device);
  if (status != noErr || device == kAudioObjectUnknown) return nil;

  AudioObjectPropertyAddress uid_address = {kAudioDevicePropertyDeviceUID,
                                            kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain};
  CFStringRef uid = NULL;
  size = sizeof(uid);
  status = AudioObjectGetPropertyData(device, &uid_address, 0, NULL, &size, &uid);
  if (status != noErr || !uid) return nil;

  return CFBridgingRelease(uid);
}

static bool device_has_output(AudioObjectID device) {
  AudioObjectPropertyAddress address = {kAudioDevicePropertyStreamConfiguration,
                                        kAudioObjectPropertyScopeOutput,
                                        kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) != noErr ||
      size == 0) {
    return false;
  }

  AudioBufferList *list = malloc(size);
  if (!list) return false;
  bool has_output = false;
  if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, list) == noErr) {
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i) {
      if (list->mBuffers[i].mNumberChannels > 0) {
        has_output = true;
        break;
      }
    }
  }
  free(list);
  return has_output;
}

// The aggregate device needs a subdevice to supply its clock, and that clock has
// to be something dependable. It deliberately does NOT have to be the device the
// user is listening on: the tap is global, so it captures every process's output
// no matter where it is routed. Picking the built-in output keeps us away from
// AirPlay and Bluetooth endpoints, which either supply no usable clock or block
// AudioDeviceStart in mach_msg indefinitely.
static NSString *clock_source_uid(void) {
  AudioObjectPropertyAddress devices_address = {kAudioHardwarePropertyDevices,
                                                kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devices_address,
                                     0, NULL, &size) != noErr) {
    return default_output_uid();
  }

  UInt32 count = size / sizeof(AudioObjectID);
  AudioObjectID *devices = malloc(size);
  if (!devices) return default_output_uid();

  NSString *result = nil;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devices_address, 0,
                                 NULL, &size, devices) == noErr) {
    for (UInt32 i = 0; i < count && !result; ++i) {
      UInt32 transport = 0;
      UInt32 transport_size = sizeof(transport);
      AudioObjectPropertyAddress transport_address = {
          kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain};
      if (AudioObjectGetPropertyData(devices[i], &transport_address, 0, NULL,
                                     &transport_size, &transport) != noErr) {
        continue;
      }
      if (transport != kAudioDeviceTransportTypeBuiltIn) continue;
      if (!device_has_output(devices[i])) continue;

      CFStringRef uid = NULL;
      UInt32 uid_size = sizeof(uid);
      AudioObjectPropertyAddress uid_address = {kAudioDevicePropertyDeviceUID,
                                                kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyElementMain};
      if (AudioObjectGetPropertyData(devices[i], &uid_address, 0, NULL, &uid_size,
                                     &uid) == noErr &&
          uid) {
        result = CFBridgingRelease(uid);
      }
    }
  }
  free(devices);

  return result ?: default_output_uid();
}

// -----------------------------------------------------------------------------
// Tap / aggregate device lifecycle
// -----------------------------------------------------------------------------

// Creates the global process tap. The tap lives inside coreaudiod, so it is
// recreated on every rebuild rather than once: if coreaudiod restarts, the old
// tap is gone and an aggregate built around its UUID keeps firing IO callbacks
// that carry no audio at all.
static bool create_tap_locked(void) {
  CATapDescription *description =
      [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
  description.name = @"sketchybar-audio-level";
  description.UUID = [NSUUID UUID];
  description.muteBehavior = CATapUnmuted;  // Never interfere with playback.
  description.privateTap = YES;             // Keep it out of other apps' device lists.

  OSStatus status = AudioHardwareCreateProcessTap(description, &g_tap_id);
  if (status != noErr || g_tap_id == kAudioObjectUnknown) {
    char code[8];
    fourcc(status, code);
    log_msg("AudioHardwareCreateProcessTap failed: %s. This is almost always a "
            "missing permission - grant the binary access under System Settings "
            "> Privacy & Security > System Audio Recording Only.",
            code);
    return false;
  }

  g_tap_uuid = description.UUID.UUIDString;
  return true;
}

static void destroy_tap_locked(void) {
  if (g_tap_id == kAudioObjectUnknown) return;
  AudioHardwareDestroyProcessTap(g_tap_id);
  g_tap_id = kAudioObjectUnknown;
  g_tap_uuid = nil;
}

static void destroy_aggregate_locked(void) {
  if (g_aggregate_id == kAudioObjectUnknown) return;

  if (g_io_proc_id) {
    AudioDeviceStop(g_aggregate_id, g_io_proc_id);
    AudioDeviceDestroyIOProcID(g_aggregate_id, g_io_proc_id);
    g_io_proc_id = NULL;
  }
  AudioHardwareDestroyAggregateDevice(g_aggregate_id);
  g_aggregate_id = kAudioObjectUnknown;
}

// Wraps the tap in a private aggregate device so we can hang an IO proc off it,
// then starts reading. Rebuilt whenever the default output device changes.
static bool create_aggregate_locked(void) {
  NSDictionary *tap_entry = @{
    @kAudioSubTapDriftCompensationKey : @YES,
    @kAudioSubTapUIDKey : g_tap_uuid,
  };
  NSString *clock_uid = clock_source_uid();
  if (!clock_uid) {
    log_msg("no usable clock source device found");
    return false;
  }

  NSDictionary *aggregate_description = @{
    @kAudioAggregateDeviceNameKey : @"sketchybar-audio-tap",
    @kAudioAggregateDeviceUIDKey : [[NSUUID UUID] UUIDString],
    @kAudioAggregateDeviceMainSubDeviceKey : clock_uid,
    @kAudioAggregateDeviceIsPrivateKey : @YES,
    @kAudioAggregateDeviceIsStackedKey : @NO,
    @kAudioAggregateDeviceTapAutoStartKey : @YES,
    @kAudioAggregateDeviceSubDeviceListKey :
        @[ @{@kAudioSubDeviceUIDKey : clock_uid} ],
    @kAudioAggregateDeviceTapListKey : @[ tap_entry ],
  };

  OSStatus status = AudioHardwareCreateAggregateDevice(
      (__bridge CFDictionaryRef)aggregate_description, &g_aggregate_id);
  if (status != noErr || g_aggregate_id == kAudioObjectUnknown) {
    char code[8];
    fourcc(status, code);
    log_msg("AudioHardwareCreateAggregateDevice failed: %s", code);
    g_aggregate_id = kAudioObjectUnknown;
    return false;
  }

  AudioStreamBasicDescription format = {0};
  UInt32 size = sizeof(format);
  AudioObjectPropertyAddress format_address = {kAudioTapPropertyFormat,
                                               kAudioObjectPropertyScopeGlobal,
                                               kAudioObjectPropertyElementMain};
  status = AudioObjectGetPropertyData(g_tap_id, &format_address, 0, NULL, &size,
                                      &format);
  double sample_rate = (status == noErr && format.mSampleRate > 0)
                           ? format.mSampleRate
                           : 48000.0;
  atomic_store_explicit(&g_sample_rate_hz, (uint32_t)sample_rate,
                        memory_order_relaxed);

  static dispatch_queue_t io_queue = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    io_queue = dispatch_queue_create("sketchybar.audio_level.io",
                                     DISPATCH_QUEUE_SERIAL);
  });

  AudioDeviceIOBlock io_block = ^(const AudioTimeStamp *now,
                                  const AudioBufferList *input_data,
                                  const AudioTimeStamp *input_time,
                                  AudioBufferList *output_data,
                                  const AudioTimeStamp *output_time) {
    (void)now;
    (void)input_time;
    (void)output_data;
    (void)output_time;
    atomic_fetch_add_explicit(&g_io_callbacks, 1, memory_order_relaxed);
    if (!input_data || input_data->mNumberBuffers == 0) return;

    const AudioBuffer *first = &input_data->mBuffers[0];
    UInt32 first_channels = first->mNumberChannels ? first->mNumberChannels : 1;
    UInt32 frames = first->mDataByteSize / (UInt32)(sizeof(float) * first_channels);
    if (frames == 0) return;

    atomic_fetch_add_explicit(&g_io_frames, frames, memory_order_relaxed);

    uint64_t write = atomic_load_explicit(&g_sample_write, memory_order_relaxed);

    for (UInt32 frame = 0; frame < frames; ++frame) {
      float sum = 0.0f;
      uint32_t channels_seen = 0;

      // Walking mBuffers with each buffer's own mNumberChannels handles both the
      // interleaved (1 buffer, N channels) and planar (N buffers, 1 channel)
      // layouts a tap can hand us.
      for (UInt32 buffer_index = 0; buffer_index < input_data->mNumberBuffers;
           ++buffer_index) {
        const AudioBuffer *buffer = &input_data->mBuffers[buffer_index];
        const float *samples = (const float *)buffer->mData;
        if (!samples) continue;
        UInt32 channels = buffer->mNumberChannels ? buffer->mNumberChannels : 1;
        for (UInt32 channel = 0; channel < channels; ++channel) {
          sum += samples[frame * channels + channel];
          channels_seen++;
        }
      }

      g_samples[(write + frame) & SAMPLE_RING_MASK] =
          channels_seen ? sum / (float)channels_seen : 0.0f;
    }

    atomic_store_explicit(&g_sample_write, write + frames, memory_order_release);
  };

  status = AudioDeviceCreateIOProcIDWithBlock(&g_io_proc_id, g_aggregate_id,
                                              io_queue, io_block);
  if (status != noErr) {
    char code[8];
    fourcc(status, code);
    log_msg("AudioDeviceCreateIOProcIDWithBlock failed: %s", code);
    AudioHardwareDestroyAggregateDevice(g_aggregate_id);
    g_aggregate_id = kAudioObjectUnknown;
    return false;
  }

  status = AudioDeviceStart(g_aggregate_id, g_io_proc_id);
  if (status != noErr) {
    char code[8];
    fourcc(status, code);
    log_msg("AudioDeviceStart failed: %s", code);
    destroy_aggregate_locked();
    return false;
  }

  NSString *output_uid = default_output_uid();
  log_msg("capturing at %.0f Hz, clock=%s, system output=%s", sample_rate,
          clock_uid.UTF8String,
          output_uid ? output_uid.UTF8String : "(unknown)");
  return true;
}

// Registered with atexit so the sketchybar.h helper's exit(0) - which fires as
// soon as the bar goes away - still cleans up. Leaked private aggregate devices
// otherwise pile up in CoreAudio across reloads.
static void teardown_all(void) {
  pthread_mutex_lock(&g_audio_lock);
  destroy_aggregate_locked();
  destroy_tap_locked();
  pthread_mutex_unlock(&g_audio_lock);
}

// Tears down and recreates the whole capture chain, tap included.
static bool rebuild_locked(void) {
  destroy_aggregate_locked();
  destroy_tap_locked();
  if (!create_tap_locked()) return false;
  return create_aggregate_locked();
}

// -----------------------------------------------------------------------------
// Spectrum analysis
// -----------------------------------------------------------------------------

static FFTSetup g_fft_setup;
static float g_window[FFT_SIZE];
static float g_windowed[FFT_SIZE];
static float g_real[FFT_BINS];
static float g_imag[FFT_BINS];
static float g_magnitudes[FFT_BINS];

static float g_band_edge_bin[NUM_BANDS + 1];
static float g_band_center_hz[NUM_BANDS];
static float g_band_weight[NUM_BANDS];
static float g_band_gamma[NUM_BANDS];
static float g_band_bassness[NUM_BANDS];
static float g_band_onset_share[NUM_BANDS];
static float g_band_sustain_share[NUM_BANDS];
static float g_band_fast[NUM_BANDS];
static float g_band_slow[NUM_BANDS];
static float g_bands[NUM_BANDS];
static float g_render[NUM_BANDS];
static float g_reference_db = kSilenceDb;

// Beat detector state.
static float g_prev_magnitudes[FFT_BINS];
static int g_kick_bin_lo = 1;
static int g_kick_bin_hi = 2;
static float g_flux_average = 0.0f;
static int g_frames_since_beat = 1000;
static float g_kick_env = 0.0f;

static bool spectrum_init(double sample_rate) {
  g_fft_setup = vDSP_create_fftsetup(FFT_LOG2, kFFTRadix2);
  if (!g_fft_setup) return false;
  vDSP_hann_window(g_window, FFT_SIZE, vDSP_HANN_NORM);

  double bin_hz = sample_rate / (double)FFT_SIZE;

  g_kick_bin_lo = (int)floor(kKickBandLoHz / bin_hz);
  g_kick_bin_hi = (int)ceil(kKickBandHiHz / bin_hz);
  if (g_kick_bin_lo < 1) g_kick_bin_lo = 1;
  if (g_kick_bin_hi > FFT_BINS) g_kick_bin_hi = FFT_BINS;
  if (g_kick_bin_hi <= g_kick_bin_lo) g_kick_bin_hi = g_kick_bin_lo + 1;

  for (int i = 0; i <= NUM_BANDS; ++i) {
    double t = (double)i / (double)NUM_BANDS;
    // Log spacing: without it, half the display would be devoted to 7-15kHz and
    // the entire bass range would be crammed into the first couple of points.
    double freq = kFreqMin * pow(kFreqMax / kFreqMin, t);
    g_band_edge_bin[i] = (float)(freq / bin_hz);
    if (i < NUM_BANDS) {
      double next = kFreqMin * pow(kFreqMax / kFreqMin,
                                   (double)(i + 1) / (double)NUM_BANDS);
      g_band_center_hz[i] = (float)sqrt(freq * next);
    }
  }

  // Damping profile across frequency: untouched below kBassEdgeHz and above
  // kTrebleEdgeHz, smoothly strongest right in the middle of the mid range. The
  // half-sine gives a gentle shoulder instead of an audible step at the edges,
  // and it is computed in log-frequency so the curve sits where the ear (and the
  // log-spaced display) puts it.
  float low = log2f(kBassEdgeHz);
  float high = log2f(kTrebleEdgeHz);
  float bass_fade = log2f(kBassFadeHz);
  float treble_fade = log2f(kTrebleFadeHz);

  for (int i = 0; i < NUM_BANDS; ++i) {
    float here = log2f(g_band_center_hz[i]);

    float mid = 0.0f;
    if (here > low && here < high) {
      mid = sinf((float)M_PI * (here - low) / (high - low));
    }

    // How much this band counts as bass (1 at/below kBassEdgeHz, 0 from
    // kBassFadeHz up) and as treble (0 at/below kTrebleEdgeHz, 1 from
    // kTrebleFadeHz up). Raised cosines so nothing steps.
    float bassness = 1.0f;
    if (here >= bass_fade) {
      bassness = 0.0f;
    } else if (here > low) {
      bassness = 0.5f * (1.0f + cosf((float)M_PI * (here - low) / (bass_fade - low)));
    }

    float trebleness = 0.0f;
    if (here >= treble_fade) {
      trebleness = 1.0f;
    } else if (here > high) {
      trebleness =
          0.5f * (1.0f - cosf((float)M_PI * (here - high) / (treble_fade - high)));
    }

    g_band_weight[i] = 1.0f - (1.0f - kMidSensitivity) * mid;
    // Cap the treble end below the bass end so a kick is always the tallest
    // event on the line.
    g_band_weight[i] *= 1.0f - (1.0f - kTrebleSwing) * trebleness;
    g_band_gamma[i] = 1.0f + (kMidGamma - 1.0f) * mid;

    g_band_bassness[i] = bassness;
    g_band_onset_share[i] =
        kOnsetShareDefault + (kOnsetShareBass - kOnsetShareDefault) * bassness;
    g_band_sustain_share[i] =
        kSustainShareDefault + (kSustainShareBass - kSustainShareDefault) * bassness;
  }

  return true;
}

// Runs one FFT over the most recent FFT_SIZE samples and folds the result into
// g_bands. Returns the loudest band level in dB so the caller can decide whether
// anything is playing at all.
static float spectrum_update(void) {
  uint64_t write = atomic_load_explicit(&g_sample_write, memory_order_acquire);
  if (write < FFT_SIZE) return -200.0f;

  uint64_t start = write - FFT_SIZE;
  for (int i = 0; i < FFT_SIZE; ++i) {
    g_windowed[i] = g_samples[(start + (uint64_t)i) & SAMPLE_RING_MASK];
  }
  vDSP_vmul(g_windowed, 1, g_window, 1, g_windowed, 1, FFT_SIZE);

  DSPSplitComplex split = {.realp = g_real, .imagp = g_imag};
  vDSP_ctoz((const DSPComplex *)g_windowed, 2, &split, 1, FFT_BINS);
  vDSP_fft_zrip(g_fft_setup, &split, 1, FFT_LOG2, kFFTDirection_Forward);

  // zrip packs Nyquist into imagp[0]; zero it so bin 0 is pure DC and cannot
  // leak a spurious high-frequency term into the first band.
  split.imagp[0] = 0.0f;
  vDSP_zvabs(&split, 1, g_magnitudes, 1, FFT_BINS);

  // zrip returns results scaled by 2, and the Hann window halves the amplitude.
  float scale = 1.0f / (float)FFT_SIZE;
  vDSP_vsmul(g_magnitudes, 1, &scale, g_magnitudes, 1, FFT_BINS);

  // Spectral flux over the kick band: only *rising* bins count, because an onset
  // is energy appearing, not energy present. A sustained bass note holds its
  // magnitude steady and so contributes nothing here, which is exactly the
  // discrimination the continuous onset term could not make.
  float flux = 0.0f;
  for (int k = g_kick_bin_lo; k < g_kick_bin_hi; ++k) {
    float rise = g_magnitudes[k] - g_prev_magnitudes[k];
    if (rise > 0.0f) flux += rise;
  }
  memcpy(g_prev_magnitudes, g_magnitudes, sizeof(g_prev_magnitudes));

  float frame_max_db = -200.0f;
  float raw_db[NUM_BANDS];

  for (int b = 0; b < NUM_BANDS; ++b) {
    int lo = (int)floorf(g_band_edge_bin[b]);
    int hi = (int)ceilf(g_band_edge_bin[b + 1]);
    if (lo < 1) lo = 1;
    if (hi <= lo) hi = lo + 1;
    if (hi > FFT_BINS) hi = FFT_BINS;
    if (lo >= FFT_BINS) lo = FFT_BINS - 1;

    float peak = 0.0f;
    for (int k = lo; k < hi; ++k) peak = fmaxf(peak, g_magnitudes[k]);

    float db = 20.0f * log10f(peak + 1e-9f);
    db += kTiltDbPerOctave * log2f(g_band_center_hz[b] / kTiltPivotHz);
    raw_db[b] = db;
    frame_max_db = fmaxf(frame_max_db, db);
  }

  // One reference for the whole display, so the *relative* shape across
  // frequency is preserved. Normalising each band against its own history would
  // make a near-silent treble band look as loud as the kick.
  if (frame_max_db > g_reference_db) {
    g_reference_db += (frame_max_db - g_reference_db) * kReferenceAttack;
  } else {
    g_reference_db += (frame_max_db - g_reference_db) * kReferenceRelease;
  }
  if (g_reference_db < kSilenceDb) g_reference_db = kSilenceDb;

  bool silent = frame_max_db < kSilenceDb;

  // Threshold the flux against its own recent average, so the detector tracks
  // whatever the track is doing rather than needing an absolute level.
  g_frames_since_beat++;
  bool beat = !silent && flux > 1e-6f &&
              flux > g_flux_average * kFluxThreshold &&
              g_frames_since_beat >= kBeatRefractoryFrames;
  if (beat) {
    g_frames_since_beat = 0;
    g_kick_env = 1.0f;
  } else {
    g_kick_env *= kKickDecay;
  }
  // Update the average *after* thresholding, so a hit does not raise the bar it
  // was just measured against.
  g_flux_average += (flux - g_flux_average) * kFluxAvgRate;
  if (silent) {
    g_flux_average = 0.0f;
    g_kick_env = 0.0f;
  }

  for (int b = 0; b < NUM_BANDS; ++b) {
    float level = silent ? 0.0f : 1.0f + (raw_db[b] - g_reference_db) / kRangeDb;
    level = fminf(fmaxf(level, 0.0f), 1.0f);

    // Per-band transient detection. The fast envelope chases the attack, the
    // slow one represents what this band has been holding; the gap is the onset.
    // A sustained bass note drives both equally and so scores no onset at all,
    // while the leading edge of a kick spikes the fast one and lights this up.
    if (level > g_band_fast[b]) {
      g_band_fast[b] += (level - g_band_fast[b]) * kBandFastAttack;
    } else {
      g_band_fast[b] += (level - g_band_fast[b]) * kBandFastRelease;
    }
    g_band_slow[b] += (level - g_band_slow[b]) * kBandSlowRate;

    float onset = (g_band_fast[b] - g_band_slow[b]) * kOnsetGain;
    onset = fminf(fmaxf(onset, 0.0f), 1.0f);

    // In the bass the onset carries most of the height and the sustained level
    // little, which is what separates the kick from the bassline underneath it.
    float target = g_band_sustain_share[b] * level + g_band_onset_share[b] * onset;
    target = fminf(fmaxf(target, 0.0f), 1.0f);

    // Gamma first, then height. The exponent is what actually makes the mids
    // less *sensitive* - it pushes small values down hard while leaving a loud
    // passage nearly untouched - and the weight then caps how tall they can get.
    if (g_band_gamma[b] != 1.0f) target = powf(target, g_band_gamma[b]);
    target *= g_band_weight[b];


    if (target > g_bands[b]) {
      g_bands[b] += (target - g_bands[b]) * kBandAttack;
    } else {
      g_bands[b] += (target - g_bands[b]) * kBandRelease;
    }
  }

  // The kick gesture is applied AFTER the ballistics, never through them. The
  // band release is deliberately slow (~0.33s) to keep the spectrum from
  // strobing, but that is far too slow for a percussive hit: at 120 BPM the
  // band cannot fall between one kick and the next, which props the bass floor
  // up and destroys the contrast the slam exists to create. Overlaying it here
  // lets the gesture keep its own fast decay.
  for (int b = 0; b < NUM_BANDS; ++b) {
    // In the bass a kick claims the height outright rather than adding to what
    // is already there, so the gesture is the same size every time regardless
    // of what the bassline underneath happens to be doing.
    float value = fmaxf(g_bands[b], g_kick_env * kBassSlamShare * g_band_bassness[b]);
    // Everything else swells in sympathy, so the rhythm reads across the whole
    // line rather than only in the left quarter.
    value *= 1.0f + kWholeLinePulse * g_kick_env;
    g_render[b] = fminf(fmaxf(value, 0.0f), 1.0f);
  }

  return frame_max_db;
}

// -----------------------------------------------------------------------------
// main
// -----------------------------------------------------------------------------

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 5) {
      printf("Usage: %s \"<graph-item-name>\" \"<event-name>\" \"<fps>\" "
             "\"<width-in-points>\"\n",
             argv[0]);
      return 1;
    }

    const char *graph_name = argv[1];
    const char *event_name = argv[2];
    uint32_t fps = (uint32_t)atoi(argv[3]);
    uint32_t width = (uint32_t)atoi(argv[4]);
    if (fps == 0) fps = 30;
    if (width == 0) width = 350;

    alarm(0);
    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);

    log_msg("startup: graph=%s event=%s fps=%u width=%u bands=%d", graph_name,
            event_name, fps, width, NUM_BANDS);

    pthread_mutex_lock(&g_audio_lock);
    bool tapped = create_tap_locked();
    pthread_mutex_unlock(&g_audio_lock);
    if (!tapped) return 1;
    atexit(teardown_all);

    // CoreAudio's aggregate-device calls talk to coreaudiod over mach and can
    // block indefinitely when the current output is uncooperative (an AirPlay
    // device, for instance). Do the setup off the main thread and move on if it
    // does not land quickly, so a wedged coreaudiod degrades the visualizer to a
    // flat line instead of hanging a process the bar spawned.
    dispatch_queue_t setup_queue =
        dispatch_queue_create("sketchybar.audio_level.setup", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t setup_done = dispatch_semaphore_create(0);
    dispatch_async(setup_queue, ^{
      pthread_mutex_lock(&g_audio_lock);
      bool running = create_aggregate_locked();
      pthread_mutex_unlock(&g_audio_lock);
      if (!running) {
        log_msg("aggregate device setup failed; waiting for a device change");
      }
      dispatch_semaphore_signal(setup_done);
    });

    if (dispatch_semaphore_wait(
            setup_done,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))) != 0) {
      log_msg("audio setup still blocked after 5s; drawing a flat line until it "
              "completes");
    }

    if (!spectrum_init((double)atomic_load(&g_sample_rate_hz))) {
      log_msg("vDSP_create_fftsetup failed");
      return 1;
    }

    // Rebuild against the new clock source when the user switches output. The
    // stall watchdog below rebuilds on this same queue, so the two serialise.
    dispatch_queue_t listener_queue =
        dispatch_queue_create("sketchybar.audio_level.listener",
                              DISPATCH_QUEUE_SERIAL);
    AudioObjectPropertyAddress default_device_address = {
        kAudioHardwarePropertyDefaultSystemOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain};

    AudioObjectAddPropertyListenerBlock(
        kAudioObjectSystemObject, &default_device_address, listener_queue,
        ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
          (void)count;
          (void)addresses;
          // Give CoreAudio a moment to finish switching before we rebuild.
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                       (int64_t)(kDeviceChangeDebounceSeconds *
                                                 NSEC_PER_SEC)),
                         listener_queue, ^{
                           pthread_mutex_lock(&g_audio_lock);
                           rebuild_locked();
                           pthread_mutex_unlock(&g_audio_lock);
                         });
        });

    // Register the active/idle event with the bar.
    char event_message[512];
    snprintf(event_message, sizeof(event_message), "--add event '%s'", event_name);
    sketchybar(event_message);

    // One --push per frame carrying a full `width` of points. Pushing exactly
    // `width` values advances the graph's ring by a full lap, so the whole line
    // is replaced in place and nothing appears to scroll in from the edge.
    size_t message_capacity = 64 + strlen(graph_name) + (size_t)width * 8;
    char *push_message = malloc(message_capacity);
    if (!push_message) return 1;

    float carrier_phase = 0.0f;
    bool is_active = false;
    double last_loud_time = 0.0;
    uint32_t frames_since_report = 0;
    bool was_flat = false;
    const useconds_t frame_interval = (useconds_t)(1000000.0 / (double)fps);

    uint64_t watched_frames = atomic_load(&g_io_frames);
    double frames_moved_time = 0.0;

    while (!g_should_exit) {
      float frame_max_db = spectrum_update();

      carrier_phase += 2.0f * (float)M_PI * kCarrierDriftHz / (float)fps;
      if (carrier_phase > 2.0f * (float)M_PI) carrier_phase -= 2.0f * (float)M_PI;

      int written = snprintf(push_message, message_capacity, "--push %s", graph_name);
      float envelope_peak = 0.0f;
      float sweep_phase = 0.0f;

      for (uint32_t x = 0; x < width; ++x) {
        float t = (width > 1) ? (float)x / (float)(width - 1) : 0.0f;

        // Interpolate between adjacent bands so the envelope is a smooth curve
        // rather than 48 visible steps.
        float position = t * (float)(NUM_BANDS - 1);
        int b0 = (int)position;
        if (b0 > NUM_BANDS - 2) b0 = NUM_BANDS - 2;
        if (b0 < 0) b0 = 0;
        float frac = position - (float)b0;
        float envelope = g_render[b0] * (1.0f - frac) + g_render[b0 + 1] * frac;
        if (envelope > envelope_peak) envelope_peak = envelope;

        // Accumulate the phase as we walk x rather than evaluating a fixed
        // frequency, so the ripple can tighten towards the treble end without a
        // discontinuity where the rate changes.
        float bass_cycles = kCarrierCyclesBass * (1.0f - kKickLobeNarrow * g_kick_env);
        float local_cycles =
            bass_cycles + (kCarrierCyclesTreble - bass_cycles) * t;
        sweep_phase += 2.0f * (float)M_PI * local_cycles / (float)width;

        float carrier = sinf(sweep_phase + carrier_phase);
        float value = 0.5f + kMaxSwing * envelope * carrier;

        written += snprintf(push_message + written,
                            message_capacity - (size_t)written, " %.3f", value);
      }

      // The bar is always running, so do not spend a 525-point message and a
      // full graph redraw 30 times a second describing a line that is already
      // flat. Once silence has settled the frame is skipped entirely; the first
      // frame of silence still goes out so the line actually lands flat.
      bool flat = envelope_peak <= 0.0005f;
      if (!flat || !was_flat) {
        sketchybar(push_message);
      }
      was_flat = flat;

      struct timespec now_spec;
      clock_gettime(CLOCK_MONOTONIC, &now_spec);
      double now = (double)now_spec.tv_sec + (double)now_spec.tv_nsec / 1e9;
      if (frames_moved_time == 0.0) frames_moved_time = now;

      // Stall watchdog. A healthy tap delivers frames continuously, silence
      // included, so a frame count that stops moving means the capture chain is
      // dead (coreaudiod restarted, a wake that never resumed the device, ...).
      // Nothing else notices that, so rebuild it from scratch.
      uint64_t io_frames = atomic_load(&g_io_frames);
      if (io_frames != watched_frames) {
        watched_frames = io_frames;
        frames_moved_time = now;
      } else if (now - frames_moved_time > kStallSeconds &&
                 !atomic_exchange(&g_rebuild_pending, true)) {
        log_msg("no audio frames for %.0fs; rebuilding tap and aggregate",
                now - frames_moved_time);
        frames_moved_time = now;
        dispatch_async(listener_queue, ^{
          pthread_mutex_lock(&g_audio_lock);
          rebuild_locked();
          pthread_mutex_unlock(&g_audio_lock);
          atomic_store(&g_rebuild_pending, false);
        });
      }

      if (envelope_peak > kActiveThreshold) last_loud_time = now;
      bool should_be_active = (now - last_loud_time) < kIdleDelaySeconds;

      // Only on transitions - the item animates its colour on each of these.
      if (should_be_active != is_active) {
        is_active = should_be_active;
        char trigger_message[512];
        snprintf(trigger_message, sizeof(trigger_message),
                 "--trigger '%s' active='%d'", event_name, is_active ? 1 : 0);
        sketchybar(trigger_message);
      }

      // Periodic health line: callbacks==0 means the IO proc never fired, while
      // callbacks climbing with a flat spectrum means the tap is handing us pure
      // silence (which is what a silently-denied audio permission looks like).
      if (++frames_since_report >= fps * 5) {
        frames_since_report = 0;
        log_msg("io_callbacks=%llu io_frames=%llu max_db=%.1f ref_db=%.1f "
                "bass=%.2f mid=%.2f treble=%.2f kick=%.2f active=%d",
                (unsigned long long)atomic_load(&g_io_callbacks),
                (unsigned long long)atomic_load(&g_io_frames), frame_max_db,
                g_reference_db, g_bands[NUM_BANDS / 8],
                g_bands[NUM_BANDS / 2], g_bands[NUM_BANDS - NUM_BANDS / 6], g_kick_env,
                is_active ? 1 : 0);
      }

      usleep(frame_interval);
    }

    free(push_message);
  }
  return 0;
}
