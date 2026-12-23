// Smart-HTTP receive-pack push planning and request framing.
//
// Shares client-side push validation and pack closure with
// LocalRemoteTransport via PushSupport.swift; this file only adds the
// advertised-capability rules and pkt-line command framing specific to
// `git-receive-pack` over smart HTTP.
import Foundation

struct SmartHTTPPushPlan {
    var localRejects: [PushRefOutcome]
    var commandUpdates: [PushUpdate]
    var upToDateUpdates: [PushUpdate]
}

/// Validates push destinations/advertisement state, enforces advertised
/// deletion support and client-side fail-closed fast-forward rules, and
/// separates no-op up-to-date refs from commands that must be sent.
func planSmartHTTPPush(
    repository: Repository,
    specs: [PushSpec],
    advertisement: RefAdvertisement
) throws -> SmartHTTPPushPlan {
    let zero = GitHash.zeroOid()
    var seenDestinations = Set<String>()
    for spec in specs {
        guard Repository.isValidRefFullName(spec.dst) else {
            throw GitError.invalidRefName(
                "push destination \"\(spec.dst)\" is not a valid ref name")
        }
        guard seenDestinations.insert(spec.dst).inserted else {
            throw GitError.object("duplicate push destination \"\(spec.dst)\"")
        }
    }
    for (name, oid) in advertisement.refs {
        guard Repository.isValidRefFullName(name) else {
            throw GitError.invalidRefName(
                "invalid advertised ref name \"\(name)\"")
        }
        guard oid.count == 40, GitHash.isHexOid(oid), !GitHash.isZeroId(oid) else {
            throw GitError.object(
                "advertised ref \(name) has invalid object id \"\(oid)\"")
        }
    }

    let advertised = advertisement.refs
    let canDelete = advertisement.capabilities.contains("delete-refs")
    var rejects: [PushRefOutcome] = []
    var commands: [PushUpdate] = []
    var upToDate: [PushUpdate] = []
    for spec in specs {
        let old = advertised[spec.dst] ?? zero
        let update = PushUpdate(
            dst: spec.dst, old: old, new: spec.srcOid, force: spec.force)
        if update.new == nil && !canDelete {
            rejects.append(PushRefOutcome(
                refName: update.dst,
                accepted: false,
                message: "remote does not advertise delete-refs capability"))
            continue
        }
        if let message = pushRejectionMessage(
            repository: repository, update: update, zero: zero)
        {
            rejects.append(PushRefOutcome(
                refName: update.dst, accepted: false, message: message))
            continue
        }
        if let new = update.new, new == update.old {
            upToDate.append(update)
        } else {
            commands.append(update)
        }
    }
    return SmartHTTPPushPlan(
        localRejects: rejects,
        commandUpdates: commands,
        upToDateUpdates: upToDate)
}

struct ReceivePackRequest {
    var body: [UInt8]
    var sideband: Bool
    var sideband64k: Bool
}

/// Builds the pkt-line receive-pack command list (with requested capabilities
/// matched to the advertisement and no thin-pack) followed by a flush-pkt.
/// The pack bytes, if any, are appended by the caller.
func buildReceivePackRequest(
    updates: [PushUpdate],
    capabilities: Set<String>
) throws -> ReceivePackRequest {
    guard capabilities.contains("report-status") else {
        throw GitError.object(
            "remote receive-pack does not advertise report-status capability")
    }
    let sideband64k = capabilities.contains("side-band-64k")
    let sideband = sideband64k || capabilities.contains("side-band")
    var requested: [String] = ["report-status"]
    if sideband64k {
        requested.append("side-band-64k")
    } else if capabilities.contains("side-band") {
        requested.append("side-band")
    }
    if capabilities.contains("ofs-delta") {
        requested.append("ofs-delta")
    }
    if capabilities.contains(where: { $0.hasPrefix("agent=") }) {
        requested.append("agent=kestrel-git/0.1")
    }

    let zero = GitHash.zeroOid()
    var body: [UInt8] = []
    for (index, update) in updates.enumerated() {
        let newHex = update.new ?? zero
        var line = "\(update.old) \(newHex) \(update.dst)"
        if index == 0 {
            line += "\0" + requested.joined(separator: " ")
        }
        line += "\n"
        body.append(contentsOf: try encodePktLine(line))
    }
    body.append(contentsOf: flushPktLine)
    return ReceivePackRequest(
        body: body, sideband: sideband, sideband64k: sideband64k)
}
