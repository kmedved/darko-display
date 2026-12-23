// darko-display (MIT). Glass Act's ViewerController as DuoDerived's input and geometry sinks: the package can't import
// GlassActSession, so the app supplies the conformances. ViewerController has the witnesses already, on the main thread
// as both protocols assume.
import DuoDerived
import GlassActSession

extension ViewerController: @retroactive InputSink {}

extension ViewerController: @retroactive GeometrySink {}
