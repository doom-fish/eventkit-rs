import EventKit
import Foundation

private func ekrAsyncFail(
    _ error: Error,
    _ cb: @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) {
    let json = (try? ekrEncodeJSON(ekrErrorPayload(from: error))) ?? (error as NSError).localizedDescription
    json.withCString { cb(nil, $0, ctx) }
}

// ── Callback convention for all access-request thunks ─────────────────────────
//
//   result non-null (0x1) + error null   →  granted = true
//   result null            + error null  →  granted = false (denied, no error)
//   result null            + error cstr  →  error string

private func ekrAccessCompletion(
    retaining eventStore: EKEventStore,
    _ cb: @escaping @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) -> EKEventStoreRequestAccessCompletionHandler {
    { granted, error in
        withExtendedLifetime(eventStore) {
            if let error {
                ekrAsyncFail(error, cb, ctx)
            } else {
                cb(granted ? UnsafeRawPointer(bitPattern: 1) : nil, nil, ctx)
            }
        }
    }
}

// ── requestFullAccessToEvents ─────────────────────────────────────────────────

@_cdecl("ek_store_request_full_access_events_async")
public func ek_store_request_full_access_events_async(
    _ store: UnsafeMutableRawPointer?,
    _ cb: @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) {
    guard let store else {
        "missing EKEventStore".withCString { cb(nil, $0, ctx) }
        return
    }
    let eventStore = ekrBorrow(store, as: EKEventStore.self)
    let completion = ekrAccessCompletion(retaining: eventStore, cb, ctx)
    if #available(macOS 14.0, *) {
        eventStore.requestFullAccessToEvents(completion: completion)
    } else {
        eventStore.requestAccess(to: .event) { granted, _ in
            completion(granted, nil)
        }
    }
}

// ── requestFullAccessToReminders ──────────────────────────────────────────────

@_cdecl("ek_store_request_full_access_reminders_async")
public func ek_store_request_full_access_reminders_async(
    _ store: UnsafeMutableRawPointer?,
    _ cb: @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) {
    guard let store else {
        "missing EKEventStore".withCString { cb(nil, $0, ctx) }
        return
    }
    let eventStore = ekrBorrow(store, as: EKEventStore.self)
    let completion = ekrAccessCompletion(retaining: eventStore, cb, ctx)
    if #available(macOS 14.0, *) {
        eventStore.requestFullAccessToReminders(completion: completion)
    } else {
        eventStore.requestAccess(to: .reminder) { granted, _ in
            completion(granted, nil)
        }
    }
}

// ── requestWriteOnlyAccessToEvents ────────────────────────────────────────────

@_cdecl("ek_store_request_write_only_access_events_async")
public func ek_store_request_write_only_access_events_async(
    _ store: UnsafeMutableRawPointer?,
    _ cb: @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) {
    guard let store else {
        "missing EKEventStore".withCString { cb(nil, $0, ctx) }
        return
    }
    let eventStore = ekrBorrow(store, as: EKEventStore.self)
    let completion = ekrAccessCompletion(retaining: eventStore, cb, ctx)
    if #available(macOS 14.0, *) {
        eventStore.requestWriteOnlyAccessToEvents(completion: completion)
    } else {
        eventStore.requestAccess(to: .event) { granted, _ in
            completion(granted, nil)
        }
    }
}

// ── fetchReminders(matching:completion:) ──────────────────────────────────────
//
// Callback convention:
//   result = strdup'd JSON C string (caller must free via ek_string_free)
//   error  = null on success

@_cdecl("ek_store_fetch_reminders_async")
public func ek_store_fetch_reminders_async(
    _ store: UnsafeMutableRawPointer?,
    _ predicateJSON: UnsafePointer<CChar>?,
    _ cb: @convention(c) (UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer) -> Void,
    _ ctx: UnsafeMutableRawPointer
) {
    guard let store else {
        "missing EKEventStore".withCString { cb(nil, $0, ctx) }
        return
    }

    let payload: EKRReminderPredicatePayload
    do {
        payload = try ekrDecodeJSON(predicateJSON, as: EKRReminderPredicatePayload.self)
    } catch {
        ekrAsyncFail(error, cb, ctx)
        return
    }

    let eventStore = ekrBorrow(store, as: EKEventStore.self)
    let calendars: [EKCalendar]?
    do {
        calendars = try ekrResolveCalendars(store: eventStore, identifiers: payload.calendarIdentifiers)
    } catch {
        ekrAsyncFail(error, cb, ctx)
        return
    }
    if let calendars, calendars.isEmpty {
        cb(ekrCString("[]").map { UnsafeRawPointer($0) }, nil, ctx)
        return
    }

    let predicate: NSPredicate
    do {
        switch payload.kind {
        case .all:
            predicate = eventStore.predicateForReminders(in: calendars)
        case .incomplete:
            predicate = eventStore.predicateForIncompleteReminders(
                withDueDateStarting: try payload.startDate.map(ekrDate(from:)),
                ending: try payload.endDate.map(ekrDate(from:)),
                calendars: calendars
            )
        case .completed:
            predicate = eventStore.predicateForCompletedReminders(
                withCompletionDateStarting: try payload.startDate.map(ekrDate(from:)),
                ending: try payload.endDate.map(ekrDate(from:)),
                calendars: calendars
            )
        }
    } catch {
        ekrAsyncFail(error, cb, ctx)
        return
    }

    eventStore.fetchReminders(matching: predicate) { reminders in
        do {
            let json = try ekrEncodeJSON((reminders ?? []).map(ekrEncodeReminder))
            guard let cstr = ekrCString(json) else {
                "failed to allocate fetchReminders JSON result".withCString { cb(nil, $0, ctx) }
                return
            }
            cb(UnsafeRawPointer(cstr), nil, ctx)
        } catch {
            ekrAsyncFail(error, cb, ctx)
        }
    }
}
