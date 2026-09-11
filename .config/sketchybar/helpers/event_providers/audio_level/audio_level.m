// Taps system audio output with a CoreAudio process tap and streams a 0..1
// envelope into a sketchybar graph item, so the bar can draw a waveform that
// oscillates with whatever the Mac is playing.
//
//   audio_level <graph-item-name> <event-name> <fps> <points-per-frame>
//
// The graph values are centred on 0.5 and traced by a running oscillator whose
// amplitude and frequency both follow the measured level, so the bar draws a
// single continuous line that wiggles harder and faster as the audio gets
// louder, and relaxes flat to the centre in silence.

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>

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
// Tunables that are not worth an argv slot
// -----------------------------------------------------------------------------

// Anything quieter than this many dBFS maps to a flat line.
static const float kDbFloor = -60.0f;
// Per-point decay, so the line falls off smoothly instead of snapping to zero.
static const float kDecay = 0.85f;

// Beat detection. Driving the wave from absolute loudness does not work: music is
// mastered to sit near the top of the scale, so the line just pins at full swing
// for the whole song. What reads as "moving with the beat" is how far *this
// moment* rises above the song's own recent average, so we keep two envelopes and
// draw the gap between them.
//
// The fast envelope snaps up on a transient and falls back over ~150ms, so each
// kick gets its own bulge. The slow envelope drifts over ~2s and represents "how
// loud this song generally is", which is what makes a quiet track and a loud
// track both animate the same amount.
static const float kFastAttack = 0.45f;
static const float kFastRelease = 0.06f;
static const float kSlowRate = 0.004f;
// How much of a gap between the two envelopes counts as a full-scale beat.
static const float kBeatGain = 5.0f;
// A steady passage with no transients still breathes a little rather than dying
// flat; the beat term supplies the rest.
static const float kBaselineShare = 0.22f;
static const float kBeatShare = 0.90f;
// Envelope level above which we consider audio to be "playing".
static const float kActiveThreshold = 0.08f;
// How long the level must stay below the threshold before we report idle.
static const double kIdleDelaySeconds = 1.5;
// Coalescing delay after a default-output-device change, giving CoreAudio a
// moment to settle before we rebuild against the new device.
static const double kDeviceChangeDebounceSeconds = 0.3;

// Shape of the wiggle. The line ripples at kBaseWiggleHz when audio is barely
// there and speeds up towards kBaseWiggleHz + kLevelWiggleHz when it is loud,
// swinging at most kMaxSwing either side of the centre line.
static const float kBaseWiggleHz = 5.0f;
static const float kLevelWiggleHz = 7.0f;
static const float kMaxSwing = 0.45f;

#define LOG_PATH "/tmp/sketchybar_audio_level.log"
#define RING_CAPACITY 2048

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
// Lock-free SPSC ring buffer: the realtime IO block is the only producer and the
// pusher loop is the only consumer.
// -----------------------------------------------------------------------------

static float g_ring[RING_CAPACITY];
static _Atomic uint32_t g_ring_write = 0;
static _Atomic uint32_t g_ring_read = 0;

static inline void ring_push(float value) {
  uint32_t write = atomic_load_explicit(&g_ring_write, memory_order_relaxed);
  uint32_t read = atomic_load_explicit(&g_ring_read, memory_order_acquire);
  if (write - read >= RING_CAPACITY) return;  // Full; dropping is better than blocking.
  g_ring[write % RING_CAPACITY] = value;
  atomic_store_explicit(&g_ring_write, write + 1, memory_order_release);
}

static inline bool ring_pop(float *out) {
  uint32_t read = atomic_load_explicit(&g_ring_read, memory_order_relaxed);
  uint32_t write = atomic_load_explicit(&g_ring_write, memory_order_acquire);
  if (read == write) return false;
  *out = g_ring[read % RING_CAPACITY];
  atomic_store_explicit(&g_ring_read, read + 1, memory_order_release);
  return true;
}

static inline uint32_t ring_count(void) {
  uint32_t write = atomic_load_explicit(&g_ring_write, memory_order_acquire);
  uint32_t read = atomic_load_explicit(&g_ring_read, memory_order_relaxed);
  return write - read;
}

static inline void ring_drop(uint32_t count) {
  uint32_t read = atomic_load_explicit(&g_ring_read, memory_order_relaxed);
  atomic_store_explicit(&g_ring_read, read + count, memory_order_release);
}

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

// Number of input frames that collapse into a single graph point. Written during
// setup, read by the realtime IO block.
static _Atomic uint32_t g_frames_per_point = 512;
// Diagnostics: lets the periodic log distinguish "the IO proc never fires" from
// "the IO proc fires but the tap only ever hands us silence", which are the two
// ways this can look identical on the bar (a flat line).
static _Atomic uint64_t g_io_callbacks = 0;
static _Atomic uint64_t g_io_frames = 0;
static _Atomic uint32_t g_peak_millis = 0;
// Envelope state carried between IO callbacks. Touched only by the IO block.
static float g_fast_env = 0.0f;
static float g_slow_env = 0.0f;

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

// Creates the global process tap. Done once: it is the call that needs the
// "System Audio Recording" permission, and it survives output device changes.
static bool create_tap(void) {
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
static bool create_aggregate_locked(uint32_t fps, uint32_t points_per_frame) {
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

  uint32_t frames_per_point =
      (uint32_t)(sample_rate / (double)(fps * points_per_frame));
  if (frames_per_point < 1) frames_per_point = 1;
  atomic_store_explicit(&g_frames_per_point, frames_per_point,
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

    UInt32 block_frames = atomic_load_explicit(&g_frames_per_point,
                                               memory_order_relaxed);

    for (UInt32 start = 0; start < frames; start += block_frames) {
      UInt32 end = start + block_frames;
      if (end > frames) end = frames;

      double sum_of_squares = 0.0;
      uint64_t sample_count = 0;

      // Walking mBuffers with each buffer's own mNumberChannels handles both the
      // interleaved (1 buffer, N channels) and planar (N buffers, 1 channel)
      // layouts a tap can hand us.
      for (UInt32 buffer_index = 0; buffer_index < input_data->mNumberBuffers;
           ++buffer_index) {
        const AudioBuffer *buffer = &input_data->mBuffers[buffer_index];
        const float *samples = (const float *)buffer->mData;
        if (!samples) continue;
        UInt32 channels = buffer->mNumberChannels ? buffer->mNumberChannels : 1;

        for (UInt32 frame = start; frame < end; ++frame) {
          for (UInt32 channel = 0; channel < channels; ++channel) {
            float sample = samples[frame * channels + channel];
            sum_of_squares += (double)sample * (double)sample;
            sample_count++;
          }
        }
      }

      if (sample_count == 0) continue;

      float rms = (float)sqrt(sum_of_squares / (double)sample_count);
      // A linear RMS scale looks dead on a 22pt-tall graph; dB is what the ear
      // (and the eye) expects.
      float db = 20.0f * log10f(fmaxf(rms, 1e-7f));
      float level = (db - kDbFloor) / (-kDbFloor);
      level = fminf(fmaxf(level, 0.0f), 1.0f);

      // Two envelopes on the same signal: one that chases transients, one that
      // represents the song's running loudness.
      if (level > g_fast_env) {
        g_fast_env += (level - g_fast_env) * kFastAttack;
      } else {
        g_fast_env += (level - g_fast_env) * kFastRelease;
      }
      g_slow_env += (level - g_slow_env) * kSlowRate;

      // The gap between them is the beat. On a steady tone the two envelopes
      // converge and this collapses to zero, which is exactly why a constant sine
      // no longer drives the line to full swing.
      float beat = (g_fast_env - g_slow_env) * kBeatGain;
      beat = fminf(fmaxf(beat, 0.0f), 1.0f);

      float amplitude = kBaselineShare * g_slow_env + kBeatShare * beat;
      amplitude = fminf(fmaxf(amplitude, 0.0f), 1.0f);

      uint32_t millis = (uint32_t)(amplitude * 1000.0f);
      uint32_t seen = atomic_load_explicit(&g_peak_millis, memory_order_relaxed);
      if (millis > seen) {
        atomic_store_explicit(&g_peak_millis, millis, memory_order_relaxed);
      }

      ring_push(amplitude);
    }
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
  log_msg("capturing at %.0f Hz, %u frames/point, clock=%s, system output=%s",
          sample_rate, frames_per_point, clock_uid.UTF8String,
          output_uid ? output_uid.UTF8String : "(unknown)");
  return true;
}

// Registered with atexit so the sketchybar.h helper's exit(0) - which fires as
// soon as the bar goes away - still cleans up. Leaked private aggregate devices
// otherwise pile up in CoreAudio across reloads.
static void teardown_all(void) {
  pthread_mutex_lock(&g_audio_lock);
  destroy_aggregate_locked();
  if (g_tap_id != kAudioObjectUnknown) {
    AudioHardwareDestroyProcessTap(g_tap_id);
    g_tap_id = kAudioObjectUnknown;
  }
  pthread_mutex_unlock(&g_audio_lock);
}

// -----------------------------------------------------------------------------
// main
// -----------------------------------------------------------------------------

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 5) {
      printf("Usage: %s \"<graph-item-name>\" \"<event-name>\" \"<fps>\" "
             "\"<points-per-frame>\"\n",
             argv[0]);
      return 1;
    }

    const char *graph_name = argv[1];
    const char *event_name = argv[2];
    uint32_t fps = (uint32_t)atoi(argv[3]);
    uint32_t points_per_frame = (uint32_t)atoi(argv[4]);
    if (fps == 0) fps = 30;
    if (points_per_frame == 0) points_per_frame = 4;

    alarm(0);
    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);

    log_msg("startup: graph=%s event=%s fps=%u points_per_frame=%u", graph_name,
            event_name, fps, points_per_frame);

    if (!create_tap()) return 1;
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
      bool running = create_aggregate_locked(fps, points_per_frame);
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

    // Rebuild against the new clock source when the user switches output.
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
                           destroy_aggregate_locked();
                           create_aggregate_locked(fps, points_per_frame);
                           pthread_mutex_unlock(&g_audio_lock);
                         });
        });

    // Register the active/idle event with the bar.
    char event_message[512];
    snprintf(event_message, sizeof(event_message), "--add event '%s'", event_name);
    sketchybar(event_message);

    // One --push carries every point for the frame, so the bar redraws `fps`
    // times a second while the waveform advances `fps * points_per_frame`
    // points a second.
    size_t message_capacity = 64 + strlen(graph_name) + points_per_frame * 12;
    char *push_message = malloc(message_capacity);
    if (!push_message) return 1;

    float phase = 0.0f;
    float last_level = 0.0f;
    bool is_active = false;
    double last_loud_time = 0.0;
    uint32_t frames_since_report = 0;
    const useconds_t frame_interval = (useconds_t)(1000000.0 / (double)fps);

    while (!g_should_exit) {
      // If the producer has run ahead (clock drift, a stalled frame), skip the
      // backlog rather than letting the waveform lag behind the audio.
      uint32_t backlog = ring_count();
      if (backlog > points_per_frame * 4) {
        ring_drop(backlog - points_per_frame);
      }

      int written = snprintf(push_message, message_capacity, "--push %s", graph_name);
      float frame_peak = 0.0f;

      for (uint32_t point = 0; point < points_per_frame; ++point) {
        float level;
        if (!ring_pop(&level)) level = last_level * kDecay;
        last_level = level;
        if (level > frame_peak) frame_peak = level;

        // A continuous oscillator rather than a per-point sign flip. Flipping the
        // sign every point put adjacent samples at opposite extremes, which at
        // this scale draws as a picket fence of vertical bars instead of a
        // curve. Advancing a phase instead keeps neighbouring points close
        // together, so the graph renders as one line that wiggles: the audio
        // drives how far it swings and how tightly it ripples, and silence
        // collapses the amplitude to zero, leaving it flat at the centre.
        float wiggle_hz = kBaseWiggleHz + level * kLevelWiggleHz;
        phase += 2.0f * (float)M_PI * wiggle_hz / (float)(fps * points_per_frame);
        if (phase > 2.0f * (float)M_PI) phase -= 2.0f * (float)M_PI;

        float value = 0.5f + kMaxSwing * level * sinf(phase);

        written += snprintf(push_message + written,
                            message_capacity - (size_t)written, " %.4f", value);
      }

      sketchybar(push_message);

      struct timespec now_spec;
      clock_gettime(CLOCK_MONOTONIC, &now_spec);
      double now = (double)now_spec.tv_sec + (double)now_spec.tv_nsec / 1e9;

      if (frame_peak > kActiveThreshold) last_loud_time = now;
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
      // callbacks climbing with peak==0 means the tap is handing us pure silence
      // (which is what a silently-denied audio permission looks like).
      if (++frames_since_report >= fps * 5) {
        frames_since_report = 0;
        log_msg("io_callbacks=%llu io_frames=%llu peak=%.3f active=%d",
                (unsigned long long)atomic_load(&g_io_callbacks),
                (unsigned long long)atomic_load(&g_io_frames),
                atomic_exchange(&g_peak_millis, 0) / 1000.0, is_active ? 1 : 0);
      }

      usleep(frame_interval);
    }

    free(push_message);
  }
  return 0;
}
