#if os(iOS)
    import CarPlay

    /// Connects the car's screen to the app. CarPlay can launch the app without its iPhone window,
    /// so this also starts the shared model.
    final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
        private var controller: CarPlayController?

        func templateApplicationScene(
            _: CPTemplateApplicationScene,
            didConnect interfaceController: CPInterfaceController
        ) {
            controller = CarPlayController(model: .shared, interface: interfaceController)
        }

        func templateApplicationScene(
            _: CPTemplateApplicationScene,
            didDisconnectInterfaceController _: CPInterfaceController
        ) {
            controller?.disconnect()
            controller = nil
        }

        func sceneWillEnterForeground(_: UIScene) {
            Task { await AppModel.shared.refreshAfterForeground() }
        }
    }
#endif
