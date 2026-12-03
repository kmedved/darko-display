// darko-display (MIT). Glass Act's ViewerController as DuoDerived's input and geometry sinks (UI blueprint §6.2):
// the package can't import GlassActSession, so the app supplies the conformances. The witnesses already exist on
// ViewerController (`sendInput`, `setRequestedGeometry`, `requestResize`), main thread, as both protocols assume.
import DuoDerived
import GlassActSession

extension ViewerController: @retroactive InputSink {}

extension ViewerController: @retroactive GeometrySink {}
