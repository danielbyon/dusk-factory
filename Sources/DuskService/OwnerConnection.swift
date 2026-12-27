import Darwin
@preconcurrency import Dispatch
import DuskInterface
import Foundation

/// The listener never waits for a client or a database operation on the main actor.
/// A closed client only loses its reply. The submitted job runs to its own disposition.
struct OwnerConnection: Sendable {
    let reference: PortfolioReference
    let controller: Controller
    let log: OperationalLog

    func serve() async throws {
        let secret = OwnerChannel.randomBytes()
        let listener = try OwnerChannel.listen(reference, secret: secret)
        let queue = DispatchQueue(label: "dusk.owner.accept")
        let clients = DispatchGroup()
        let slots = DispatchSemaphore(value: 8)
        let incoming = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        let signals = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            return DispatchSource.makeSignalSource(signal: number, queue: queue)
        }
        let monitor = Task { await controller.monitor() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            incoming.setEventHandler {
                let socket = accept(listener, nil, nil)
                guard socket >= 0 else { return }
                guard slots.wait(timeout: .now()) == .success else {
                    close(socket)
                    return
                }
                clients.enter()
                Task {
                    defer {
                        close(socket)
                        slots.signal()
                        clients.leave()
                    }
                    do {
                        let verified = try await blocking {
                            try OwnerChannel.receive(on: socket, reference: reference, secret: secret)
                        }
                        let reply = await controller.submit(verified.request, caller: OwnerID.current)
                        try await blocking { try verified.respond(reply, on: socket) }
                    } catch {
                        // Untrusted bytes and commands must never appear in service diagnostics.
                        // Once submitted, the caller can recover the decision by its request ID.
                    }
                }
            }
            incoming.setCancelHandler {
                close(listener)
                clients.notify(queue: queue) { done.resume() }
            }
            for source in signals {
                source.setEventHandler {
                    controller.handoff.close()
                    incoming.cancel()
                }
                source.resume()
            }
            incoming.resume()
            log.record(.listening)
        }
        monitor.cancel()
        await monitor.value
        await controller.shutdown()
        for source in signals { source.cancel() }
        log.record(.drained)
    }
}
