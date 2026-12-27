#if os(iOS) && targetEnvironment(simulator)
import Foundation
import ObjectiveC

/// The iOS Simulator only. LiveKit's WebRTC always runs Apple's network monitor (`LKRTCNetworkMonitor`, an
/// `NWPathMonitor`) on iOS, and WebRTC then offers ICE candidates only on the interfaces of the current path. With a
/// full-tunnel VPN on the Mac that is the VPN's `utun` alone, and a dev LiveKit published on `127.0.0.1` never answers
/// a check sent from the tunnel's address (a socket bound to loopback cannot reply to it), so every simulator call
/// stayed "connecting" until LiveKit gave up after 10 s. Without a monitor (WebRTC logs "Failed to create
/// RTCNetworkMonitor" and treats every adapter as available) the simulator gathers on every interface of the Mac, as
/// LiveKit's macOS and Python clients do. Devices keep the monitor (network handover).
///
/// VPN adapters (`utun`: the Mac's full tunnel, Tailscale) are left out of gathering as well: a simulator on another
/// Mac (Mojo) paired its tailnet address with the dev LiveKit and lost the call whenever that tailnet node went idle
/// (VOIC-009). The dev LiveKit advertises the mini's Thunderbolt address, which Mojo reaches on a real interface.
enum RelaySimulatorNetwork {
    private static var isInstalled = false

    /// Before the first peer connection gathers candidates.
    static func install() {
        if self.isInstalled {
            return
        }
        self.isInstalled = true
        guard let monitorClass = NSClassFromString("LKRTCNetworkMonitor"), let method = class_getInstanceMethod(monitorClass, NSSelectorFromString("initWithObserver:")) else {
            return
        }
        let replacement: @convention(block) (AnyObject, UnsafeMutableRawPointer?) -> AnyObject? = { _, _ in
            return nil
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        self.ignoreVPNAdapters()
    }

    /// Before each peer connection: `-[LKRTCPeerConnectionFactory setOptions:]` with `ignoreVPNNetworkAdapter` (the
    /// options apply to the connections created after them).
    private static func ignoreVPNAdapters() {
        guard let factoryClass = NSClassFromString("LKRTCPeerConnectionFactory"), let optionsClass = NSClassFromString("LKRTCPeerConnectionFactoryOptions") as? NSObject.Type else {
            return
        }
        let selector = NSSelectorFromString("peerConnectionWithConfiguration:constraints:delegate:")
        guard let method = class_getInstanceMethod(factoryClass, selector) else {
            return
        }
        typealias Create = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject?) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: Create.self)
        let setOptions = NSSelectorFromString("setOptions:")
        let replacement: @convention(block) (AnyObject, AnyObject, AnyObject, AnyObject?) -> AnyObject? = { factory, configuration, constraints, delegate in
            let options = optionsClass.init()
            options.setValue(true, forKey: "ignoreVPNNetworkAdapter")
            if factory.responds(to: setOptions) {
                _ = factory.perform(setOptions, with: options)
            }
            return original(factory, selector, configuration, constraints, delegate)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
#endif
