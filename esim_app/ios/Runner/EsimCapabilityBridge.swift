//
//  EsimCapabilityBridge.swift
//  Runner
//
//  Reports whether this iPhone has hardware eSIM support.
//
//  Why this is a separate bridge from NativeLpaBridge
//  --------------------------------------------------
//  NativeLpaBridge talks to the vendor BLE card reader (a *physical* eSIM the
//  user carries). This bridge answers a different question: does the *phone
//  itself* have an eUICC, i.e. can we hand an activation code to iOS and let
//  the system install a profile natively?
//
//  The API
//  -------
//  CTCellularPlanProvisioning.supportsEmbeddedSIM (iOS 16.0+)
//      "A Boolean value that indicates whether the device has hardware eSIM
//       support."  -- Apple Developer Documentation, CoreTelephony.
//
//  iOS 15 and earlier have no equivalent public API, so those versions report
//  reason "ios_too_old" and the Dart layer falls back to a model allow-list.
//  (iPhone XS / XS Max / XR and later are the eSIM-capable models.)
//
//  Channel protocol (MethodChannel "com.esimshop.esim/eui")
//  ------------------------------------------------------
//  Matches the Android ESimChannel so Dart only has one code path:
//    getCapability    -> {supported, hasEuicc, euiccEnabled, multiProfile,
//                         apiLevel, reason}
//    isEsimSupported  -> Bool
//    openEsimSettings -> Bool
//
//  Note on openEsimSettings: iOS gives third-party apps no way to deep-link
//  into Settings > Cellular, so this returns false and Dart shows instructions.
//

import CoreTelephony
import Foundation

final class EsimCapabilityBridge: NSObject, FlutterPlugin {

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "com.esimshop.esim/eui",
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(EsimCapabilityBridge(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "getCapability":
            result(capability())
        case "isEsimSupported":
            result(hasEuiccHardware())
        case "openEsimSettings":
            // No supported deep link on iOS.
            result(false)
        default:
            // download / deleteProfile / switchProfile are Android-only: on iOS
            // the profile is installed by the system from a URL or QR code.
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Capability

    /// Hardware-level answer, available iOS 16+.
    private func hasEuiccHardware() -> Bool {
        if #available(iOS 16.0, *) {
            return CTCellularPlanProvisioning().supportsEmbeddedSIM
        }
        return false
    }

    private func capability() -> [String: Any?] {
        let osVersion = UIDevice.current.systemVersion
        let hasEuicc = hasEuiccHardware()

        // supportsEmbeddedSIM is true only when the hardware is present; it says
        // nothing about whether a plan is already installed, so "supported" here
        // means "this phone can install a profile", not "a slot is free".
        return [
            "supported": hasEuicc,
            "hasEuicc": hasEuicc,
            "euiccEnabled": hasEuicc,
            "multiProfile": false,
            "apiLevel": osVersion,
            "reason": reason(hasEuicc: hasEuicc),
        ]
    }

    private func reason(hasEuicc: Bool) -> String? {
        if #available(iOS 16.0, *) {
            return hasEuicc ? nil : "no_euicc_hardware"
        }
        // iOS 15 and older: no public API, caller must use the model allow-list.
        return "ios_too_old"
    }
}
