import 'package:dox_inertia/dox_inertia.dart'
    show Inertia, InertiaRenderListener;
import 'package:dox_view/dox_view.dart' show ViewEngine, ViewRenderListener;

import 'instrument.dart';
import 'span_recorder.dart';

/// A span `view.render` for each page render of dox_view (named after the
/// template) and of dox_inertia (named after the component). The data of
/// the page is never sent. Uses `ViewEngine.renderListener` and
/// `Inertia.renderListener`; both have one slot, kept as in
/// `RedisInstrument`.
class ViewInstrument extends Instrument {
  ViewInstrument();

  static const SpanRecorder _recorder = SpanRecorder();

  static ViewInstrument? _active;

  static bool _viewPut = false;
  static bool _inertiaPut = false;

  @override
  void start() {
    _active = this;
    if (!_viewPut || ViewEngine.renderListener == null) {
      _viewPut = true;
      ViewRenderListener? previous = ViewEngine.renderListener;
      ViewEngine.renderListener = (String name, Map<String, Object?> data) {
        previous?.call(name, data);
        _active?._onRender(name);
      };
    }
    if (!_inertiaPut || Inertia.renderListener == null) {
      _inertiaPut = true;
      InertiaRenderListener? previous = Inertia.renderListener;
      Inertia.renderListener = (String component, List<String> props) {
        previous?.call(component, props);
        _active?._onRender(component);
      };
    }
  }

  @override
  void stop() {
    if (identical(_active, this)) _active = null;
  }

  void _onRender(String name) {
    _recorder.record(operation: 'view.render', description: name);
  }
}
