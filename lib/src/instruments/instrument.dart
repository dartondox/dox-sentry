/// One source of child spans and breadcrumbs: it listens to a hook of a
/// Dox package. `SentryProvider` starts the instruments that are on in
/// `SentryConfig.instruments`, once per isolate, and stops them at
/// shutdown.
abstract class Instrument {
  /// add the listener
  void start();

  /// Runs after `setup()` of every provider, for a hook that another
  /// provider clears in its own `setup()`. Optional.
  void boot() {}

  /// remove the listener, where the hook allows it
  void stop();
}
