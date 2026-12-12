/// The sampling rule session replay shares with the website tag, the other SDKs and the service: a session is
/// recorded only when its bucket is below the site's sample percentage. Pure Dart, so tests can check it against
/// the shared test vectors.
library;

/// A stable number from 0 to 99 for [text]: a 32-bit hash where h starts at 0 and, for each character,
/// h = (h * 31 + character code) & 0xFFFFFFFF; the result is h % 100. The same function as the service's
/// `replay.bucket` and the website tag's.
int bucket(String text) {
  var h = 0;
  for (final code in text.codeUnits) {
    // Kept within 32 bits after every step, so the numbers stay exact on every platform (also the web).
    h = (h * 31 + code) & 0xFFFFFFFF;
  }
  return h % 100;
}

/// True when session [sid] is recorded on a site that records [sample] percent of sessions:
/// bucket("r" + sid) < sample.
bool isSampled(String sid, int sample) => bucket('r$sid') < sample;
