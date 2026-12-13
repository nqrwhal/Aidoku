//
//  WasmStd.swift
//  Aidoku
//
//  Created by Skitty on 3/31/22.
//

import Foundation
import SwiftSoup

class WasmStd: WasmImports {

    var globalStore: WasmGlobalStore

    private struct DateFormatterKey: Hashable {
        let format: String
        let locale: String?
        let timeZone: String?
    }

    private var dateFormatterCache: [DateFormatterKey: DateFormatter] = [:]

    enum ObjectType: Int {
        case null = 0
        case int = 1
        case float = 2
        case string = 3
        case bool = 4
        case array = 5
        case object = 6
        case date = 7
        case node = 8
        case unknown = 9
    }

    init(globalStore: WasmGlobalStore) {
        self.globalStore = globalStore
    }

    func export(into namespace: String = "std") {
        try? globalStore.vm.linkFunction(name: "copy", namespace: namespace, function: self.copy)
        try? globalStore.vm.linkFunction(name: "destroy", namespace: namespace, function: self.destroy)

        try? globalStore.vm.linkFunction(name: "create_null", namespace: namespace, function: self.create_null)
        try? globalStore.vm.linkFunction(name: "create_int", namespace: namespace, function: self.create_int)
        try? globalStore.vm.linkFunction(name: "create_float", namespace: namespace, function: self.create_float)
        try? globalStore.vm.linkFunction(name: "create_string", namespace: namespace, function: self.create_string)
        try? globalStore.vm.linkFunction(name: "create_bool", namespace: namespace, function: self.create_bool)
        try? globalStore.vm.linkFunction(name: "create_array", namespace: namespace, function: self.create_array)
        try? globalStore.vm.linkFunction(name: "create_object", namespace: namespace, function: self.create_object)
        try? globalStore.vm.linkFunction(name: "create_date", namespace: namespace, function: self.create_date)

        try? globalStore.vm.linkFunction(name: "typeof", namespace: namespace, function: self.typeof)
        try? globalStore.vm.linkFunction(name: "string_len", namespace: namespace, function: self.string_len)
        try? globalStore.vm.linkFunction(name: "read_string", namespace: namespace, function: self.read_string)
        try? globalStore.vm.linkFunction(name: "read_int", namespace: namespace, function: self.read_int)
        try? globalStore.vm.linkFunction(name: "read_float", namespace: namespace, function: self.read_float)
        try? globalStore.vm.linkFunction(name: "read_bool", namespace: namespace, function: self.read_bool)
        try? globalStore.vm.linkFunction(name: "read_date", namespace: namespace, function: self.read_date)
        try? globalStore.vm.linkFunction(name: "read_date_string", namespace: namespace, function: self.read_date_string)

        try? globalStore.vm.linkFunction(name: "object_len", namespace: namespace, function: self.object_len)
        try? globalStore.vm.linkFunction(name: "object_get", namespace: namespace, function: self.object_get)
        try? globalStore.vm.linkFunction(name: "object_set", namespace: namespace, function: self.object_set)
        try? globalStore.vm.linkFunction(name: "object_remove", namespace: namespace, function: self.object_remove)
        try? globalStore.vm.linkFunction(name: "object_keys", namespace: namespace, function: self.object_keys)
        try? globalStore.vm.linkFunction(name: "object_values", namespace: namespace, function: self.object_values)

        try? globalStore.vm.linkFunction(name: "array_len", namespace: namespace, function: self.array_len)
        try? globalStore.vm.linkFunction(name: "array_get", namespace: namespace, function: self.array_get)
        try? globalStore.vm.linkFunction(name: "array_set", namespace: namespace, function: self.array_set)
        try? globalStore.vm.linkFunction(name: "array_append", namespace: namespace, function: self.array_append)
        try? globalStore.vm.linkFunction(name: "array_remove", namespace: namespace, function: self.array_remove)
    }
}

// MARK: - Memory
extension WasmStd {

    var copy: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0 else { return -1 }
            if let object = self.globalStore.readStdValue(descriptor) {
                return self.globalStore.storeStdValue(object)
            }
            return -1
        }
    }

    var destroy: (Int32) -> Void {
        { descriptor in
            self.globalStore.removeStdValue(descriptor)
        }
    }
}

// MARK: - Create
extension WasmStd {

    var create_null: () -> Int32 {
        {
            self.globalStore.storeStdValue(nil)
        }
    }

    var create_int: (Int64) -> Int32 {
        { int in
            self.globalStore.storeStdValue(Int(int))
        }
    }

    var create_float: (Float64) -> Int32 {
        { float in
            self.globalStore.storeStdValue(Float(float))
        }
    }

    var create_string: (Int32, Int32) -> Int32 {
        { string, stringLen in
            if let value = self.globalStore.readString(offset: string, length: stringLen) {
                return self.globalStore.storeStdValue(value)
            }
            return -1
        }
    }

    var create_bool: (Int32) -> Int32 {
        { bool in
            self.globalStore.storeStdValue(bool != 0)
        }
    }

    var create_object: () -> Int32 {
        {
            self.globalStore.storeStdValue([String: Any?]())
        }
    }

    var create_array: () -> Int32 {
        {
            self.globalStore.storeStdValue([Any?]())
        }
    }

    var create_date: (Float64) -> Int32 {
        { time in
            self.globalStore.storeStdValue(time < 0 ? Date() : Date(timeIntervalSince1970: time))
        }
    }
}

// MARK: - Read
extension WasmStd {

    var typeof: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0, let value = self.globalStore.readStdValue(descriptor) else {
                return Int32(ObjectType.null.rawValue)
            }
            if value is NSNull {
                return Int32(ObjectType.null.rawValue)
            } else if value is String {
                return Int32(ObjectType.string.rawValue)
            } else if value is Int {
                return Int32(ObjectType.int.rawValue)
            } else if value is Float {
                return Int32(ObjectType.float.rawValue)
            } else if let number = value as? NSNumber {
                switch CFNumberGetType(number) {
                    case .floatType, .float32Type, .float64Type, .cgFloatType:
                        return Int32(ObjectType.float.rawValue)
                    default:
                        return Int32(ObjectType.int.rawValue)
                }
            } else if value is Bool {
                return Int32(ObjectType.bool.rawValue)
            }
            if type(of: value) is AnyClass {
                if value is NSArray {
                    return Int32(ObjectType.array.rawValue)
                } else if value is NSDictionary {
                    return Int32(ObjectType.object.rawValue)
                } else if value is SwiftSoup.Element || value is SwiftSoup.Elements {
                    return Int32(ObjectType.node.rawValue)
                }
            } else if value is [Any?] {
                return Int32(ObjectType.array.rawValue)
            } else if value is [String: Any?] {
                return Int32(ObjectType.object.rawValue)
            }
            if value is KVCObject
                || value is Manga || value is Chapter || value is FilterBase || value is Listing
                || value is WasmRequestObject || value is WasmResponseObject {
                return Int32(ObjectType.object.rawValue)
            } else if value is Date {
                return Int32(ObjectType.date.rawValue)
            } else if value is SwiftSoup.Element || value is SwiftSoup.Elements {
                return Int32(ObjectType.node.rawValue)
            }
            return Int32(ObjectType.unknown.rawValue)
        }
    }

    var string_len: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0 else { return -1 }
            if let string = self.globalStore.readStdValue(descriptor) as? String {
                return Int32(string.utf8.count)
            }
            return -1
        }
    }

    var read_string: (Int32, Int32, Int32) -> Void {
        { descriptor, buffer, size in
            guard descriptor >= 0, size >= 0 else { return }
            if let string = self.globalStore.readStdValue(descriptor) as? String, Int(size) <= string.utf8.count {
                self.globalStore.write(bytes: string.utf8.dropLast(string.utf8.count - Int(size)), offset: buffer)
            }
        }
    }

    var read_int: (Int32) -> Int64 {
        { descriptor in
            guard descriptor >= 0 else { return -1 }
            let value = self.globalStore.readStdValue(descriptor)
            if let int = value as? Int {
                return Int64(int)
            } else if let float = value as? Float {
                return Int64(float)
            } else if let string = value as? String, let int = Int(string) {
                return Int64(int)
            } else if let bool = value as? Bool {
                return Int64(bool ? 1 : 0)
            } else if let number = value as? NSNumber {
                return number.int64Value
            }
            return -1
        }
    }

    var read_float: (Int32) -> Float64 {
        { descriptor in
            guard descriptor >= 0 else { return -1 }
            let value = self.globalStore.readStdValue(descriptor)
            if let float = value as? Float {
                return Float64(float)
            } else if let int = value as? Int {
                return Float64(int)
            } else if let string = value as? String, let float = Float(string) {
                return Float64(float)
            } else if let number = value as? NSNumber {
                return number.doubleValue
            }
            return -1
        }
    }

    var read_bool: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0 else { return 0 }
            let value = self.globalStore.readStdValue(descriptor)
            if let bool = value as? Bool {
                return Int32(bool ? 1 : 0)
            } else if let int = value as? Int {
                return Int32(int != 0 ? 1 : 0)
            }
            return 0
        }
    }

    var read_date: (Int32) -> Float64 {
        { descriptor in
            if descriptor >= 0, let date = self.globalStore.readStdValue(descriptor) as? Date {
                return Float64(date.timeIntervalSince1970)
            } else {
                return -1
            }
        }
    }

    var read_date_string: (Int32, Int32, Int32, Int32, Int32, Int32, Int32) -> Float64 {
        { descriptor, format, formatLen, locale, localeLen, timeZone, timeZoneLen in
            guard descriptor >= 0, formatLen > 0 else { return -1 }
            if let string = self.globalStore.readStdValue(descriptor) as? String,
               let formatString = self.globalStore.readString(offset: format, length: formatLen) {
                let localeString = localeLen > 0 ? self.globalStore.readString(offset: locale, length: localeLen) : nil
                let timeZoneString = timeZoneLen > 0 ? self.globalStore.readString(offset: timeZone, length: timeZoneLen) : nil

                let key = DateFormatterKey(format: formatString, locale: localeString, timeZone: timeZoneString)
                let formatter: DateFormatter
                if let cached = self.dateFormatterCache[key] {
                    formatter = cached
                } else {
                    if self.dateFormatterCache.count >= 32 {
                        self.dateFormatterCache.removeAll(keepingCapacity: true)
                    }
                    let newFormatter = DateFormatter()
                    if let localeString {
                        newFormatter.locale = Locale(identifier: localeString)
                    }
                    if let timeZoneString {
                        newFormatter.timeZone = TimeZone(identifier: timeZoneString)
                    }
                    newFormatter.dateFormat = formatString
                    self.dateFormatterCache[key] = newFormatter
                    formatter = newFormatter
                }
                if let date = formatter.date(from: string) {
                    return Float64(date.timeIntervalSince1970)
                }
            }
            return -1
        }
    }
}

// MARK: - Object
extension WasmStd {

    var object_len: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0, let value = self.globalStore.readStdValue(descriptor) else { return 0 }
            if type(of: value) is AnyClass, let dict = value as? NSDictionary {
                return Int32(dict.count)
            } else if let dict = value as? [String: Any?] {
                return Int32(dict.count)
            }
            return 0
        }
    }

    var object_get: (Int32, Int32, Int32) -> Int32 {
        { descriptor, key, keyLen in
            guard descriptor >= 0, keyLen > 0 else { return -1 }
            guard let keyString = self.globalStore.readString(offset: key, length: keyLen),
                  let rawValue = self.globalStore.readStdValue(descriptor) else {
                return -1
            }
            if type(of: rawValue) is AnyClass, let dict = rawValue as? NSDictionary {
                if let object = dict.object(forKey: keyString) {
                    return self.globalStore.storeStdValue(object)
                }
                return -1
            } else if let dict = rawValue as? [String: Any?] {
                if let object = dict[keyString] {
                    return self.globalStore.storeStdValue(object)
                }
                return -1
            } else if let object = rawValue as? KVCObject,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)

            // for iOS 14
            } else if let object = rawValue as? Manga,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)
            } else if let object = rawValue as? Chapter,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)
            } else if let object = rawValue as? FilterBase,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)
            } else if let object = rawValue as? Listing,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)
            } else if let object = rawValue as? WasmRequestObject,
                      let value = object.valueByPropertyName(name: keyString) {
                return self.globalStore.storeStdValue(value)
            }
            return -1
        }
    }

    var object_set: (Int32, Int32, Int32, Int32) -> Void {
        { descriptor, key, keyLen, value in
            guard descriptor >= 0, keyLen >= 0, value >= 0 else { return }
            if let keyString = self.globalStore.readString(offset: key, length: keyLen),
               let valueToSet = self.globalStore.readStdValue(value) {
                self.globalStore.mutateStdObject(descriptor) { object in
                    object[keyString] = valueToSet
                }
            }
        }
    }

    var object_remove: (Int32, Int32, Int32) -> Void {
        { descriptor, key, keyLen in
            guard descriptor >= 0, keyLen >= 0 else { return }
            if let keyString = self.globalStore.readString(offset: key, length: keyLen) {
                self.globalStore.mutateStdObject(descriptor) { object in
                    object.removeValue(forKey: keyString)
                }
            }
        }
    }

    var object_keys: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0, let value = self.globalStore.readStdValue(descriptor) else { return -1 }
            if type(of: value) is AnyClass, let dict = value as? NSDictionary {
                return self.globalStore.storeStdValue(dict.allKeys.map { $0 as Any? })
            } else if let object = value as? [String: Any?] {
                return self.globalStore.storeStdValue(object.keys.map { $0 as Any? })
            }
            return -1
        }
    }

    var object_values: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0, let value = self.globalStore.readStdValue(descriptor) else { return -1 }
            if type(of: value) is AnyClass, let dict = value as? NSDictionary {
                return self.globalStore.storeStdValue(dict.allValues.map { $0 as Any? })
            } else if let object = value as? [String: Any?] {
                return self.globalStore.storeStdValue(Array(object.values))
            }
            return -1
        }
    }
}

// MARK: - Array
extension WasmStd {

    var array_len: (Int32) -> Int32 {
        { descriptor in
            guard descriptor >= 0, let value = self.globalStore.readStdValue(descriptor) else { return 0 }
            if type(of: value) is AnyClass, let array = value as? NSArray {
                return Int32(array.count)
            } else if let array = value as? [Any?] {
                return Int32(array.count)
            }
            return 0
        }
    }

    var array_get: (Int32, Int32) -> Int32 {
        { descriptor, index in
            guard descriptor >= 0, index >= 0, let rawValue = self.globalStore.readStdValue(descriptor) else { return -1 }
            let idx = Int(index)
            if type(of: rawValue) is AnyClass, let array = rawValue as? NSArray {
                guard idx < array.count else { return -1 }
                return self.globalStore.storeStdValue(array.object(at: idx))
            } else if let array = rawValue as? [Any?] {
                guard idx < array.count else { return -1 }
                return self.globalStore.storeStdValue(array[idx])
            }
            return -1
        }
    }

    var array_set: (Int32, Int32, Int32) -> Void {
        { descriptor, index, value in
            guard descriptor >= 0, value >= 0, index >= 0 else { return }
            if let valueToSet = self.globalStore.readStdValue(value) {
                let idx = Int(index)
                self.globalStore.mutateStdArray(descriptor) { array in
                    guard idx < array.count else { return }
                    array[idx] = valueToSet
                }
            }
        }
    }

    var array_append: (Int32, Int32) -> Void {
        { descriptor, value in
            guard descriptor >= 0, value >= 0 else { return }
            if let valueToAppend = self.globalStore.readStdValue(value) {
                self.globalStore.mutateStdArray(descriptor) { array in
                    array.append(valueToAppend)
                }
            }
        }
    }

    var array_remove: (Int32, Int32) -> Void {
        { descriptor, index in
            guard descriptor >= 0, index >= 0 else { return }
            let idx = Int(index)
            self.globalStore.mutateStdArray(descriptor) { array in
                guard idx < array.count else { return }
                array.remove(at: idx)
            }
        }
    }
}
