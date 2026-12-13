//
//  UISwitch.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 2/12/22.
//

import ObjectiveC
import UIKit

extension UISwitch {
    private enum AssociatedKeys {
        static var defaultsKey: UInt8 = 0
        static var handler: UInt8 = 0
        static var targetsAttached: UInt8 = 0
    }

    private final class HandlerBox {
        let handler: (Bool) -> Void
        init(_ handler: @escaping (Bool) -> Void) {
            self.handler = handler
        }
    }

    var defaultsKey: String? {
        get {
            objc_getAssociatedObject(self, &AssociatedKeys.defaultsKey) as? String
        }
        set {
            objc_setAssociatedObject(self, &AssociatedKeys.defaultsKey, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            if (objc_getAssociatedObject(self, &AssociatedKeys.targetsAttached) as? Bool) != true {
                objc_setAssociatedObject(self, &AssociatedKeys.targetsAttached, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                addTarget(self, action: #selector(toggleDefaultsSetting), for: .valueChanged)
                addTarget(self, action: #selector(notifyHandler), for: .valueChanged)
            }
            if let key = newValue {
                isOn = UserDefaults.standard.bool(forKey: key)
            } else {
                isOn = false
            }
        }
    }

    @objc func handleChange(_ handler: @escaping (Bool) -> Void) {
        objc_setAssociatedObject(self, &AssociatedKeys.handler, HandlerBox(handler), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc func toggleDefaultsSetting() {
        if let key = defaultsKey {
            UserDefaults.standard.set(isOn, forKey: key)
        }
    }

    @objc func notifyHandler() {
        if let box = objc_getAssociatedObject(self, &AssociatedKeys.handler) as? HandlerBox {
            box.handler(isOn)
        }
        if let key = defaultsKey {
            NotificationCenter.default.post(name: Notification.Name(key), object: isOn)
        }
    }
}
