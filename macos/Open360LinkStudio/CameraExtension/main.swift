import CoreMediaIO
import Foundation

let providerSource = Open360CameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
