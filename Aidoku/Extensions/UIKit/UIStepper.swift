//
//  UIStepper.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 4/21/22.
//

import ObjectiveC
import UIKit

extension UIStepper {
    private enum AssociatedKeys {
        static var defaultsKey: UInt8 = 0
        static var handler: UInt8 = 0
        static var targetsAttached: UInt8 = 0
    }

    private final class HandlerBox {
        let handler: (Double) -> Void
        init(_ handler: @escaping (Double) -> Void) {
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
                value = UserDefaults.standard.double(forKey: key)
            } else {
                value = 0
            }
        }
    }

    @objc func handleChange(_ handler: @escaping (Double) -> Void) {
        objc_setAssociatedObject(self, &AssociatedKeys.handler, HandlerBox(handler), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc func toggleDefaultsSetting() {
        guard let key = defaultsKey else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    @objc func notifyHandler() {
        if let box = objc_getAssociatedObject(self, &AssociatedKeys.handler) as? HandlerBox {
            box.handler(value)
        }
        if let key = defaultsKey {
            NotificationCenter.default.post(name: Notification.Name(key), object: value)
        }
    }
}
