# Assignment and recovery

## 1. Follow one operation

Use the operation UUID in the assignment receipt. Keep the portfolio directory, history UUID and request ID with it.

```sh
"$DUSK" --json receipt "$PORTFOLIO" "$HISTORY" "$REQUEST"
"$DUSK" --json operation "$PORTFOLIO" "$HISTORY" "$OPERATION"
```

The receipt describes the decision at its original revision. The operation view shows the latest committed evidence. A historical intent keeps its initial `unsent` value even after dispatch.

1. `binding` identifies the current assignment grant. `uses` includes any renewals. `eligible` describes the permission and recovery gates. Capacity, writer checks and a compatible receiver still have to pass.
2. Each claim reserves a slot and all required writer resources together. A recovered claim starts out uncertain. Only the receiver can close the launch path. A lost connection leaves that question open.
3. `initiatedAt` records the local send. `acceptedAt` records the receiver's acceptance. `activityAt` records observed activity. A fast operation may finish between observations.
4. `terminal` describes the owning turn's result. `observer` reports the latest independent check. `partialEffect` preserves an earlier incomplete effect, and `independentEffect` retains positive proof even when acceptance is unknown. Check `verifiedAt`, `launchClosed` and `observedAfterClosure` separately. A partial effect can outlast its writer. Only a writer check after launch closure permits release. If the receiver excludes a launch and the effect remains unknown, Dusk keeps checking before it can offer the operation again.
5. `acknowledged` is the contiguous sequence saved on the Mac. `reportedThrough` shows the prefix the receiver has confirmed. Compare both with `highWater` and `stream`. Dusk retains later events and acts on a Stop even across a hole. A separate `observationGap` means information was lost before numbering.

A reconstructed interruption appears in `sawReconstructedInterruption`. It cannot end the owning turn, release a reservation or authorize a retry. If the owning connection reports an unexplained interruption, `clarificationRequired` identifies the need for an Owner decision. An identified Stop applies immediately.

The standard service has no live receiver. It records review permissions and can inspect operations. The disposable qualification host supplies an execution client through Dependencies. Only that host accepts a matching synthetic scratch permission. A read-only review cannot write to scratch.

## 2. Change authority

Use the current `payload.expected` from status when increasing authority. Submit each decision as a private JSON document using `dusk COMMAND DIR HISTORY FILE`. Preserve the original ID if the response is lost. Running the command again creates a new request.

1. **Expired assignment.** Submit a fresh `authorize-assignment` document with the current task revision and unchanged effect. Dusk requires positive evidence that the whole operation is unsent. It consumes the new grant once, keeps the operation UUID and preserves earlier uses and receipts. A revocation or unresolved delivery prevents renewal.
2. **Different effect.** Use `replace-assignment` with `predecessor` set to the current operation UUID and `permission` set to the complete new assignment document. Dusk rechecks the original task, recipient, responsibility, target, agreement, restrictions and proof of non-delivery. A valid change gets a fresh operation. Follow `replaces` and `supersededBy` to inspect both intents. In this build, only the controlled fixture offers a different permitted scratch effect.
3. **Stop.** Use `stop` with the `operation` UUID. Include `attempt` to reject a stale target. Check the committed restriction first, then `pendingControls`, `controlDelivered`, actual termination and writer clearance. An earlier send may already have reached the receiver. Revoking a narrower grant still holds the affected action under a broader grant.
4. **Uncertain effect.** Inspect the original attempt first. A verified effect cannot run again. For a genuinely ambiguous result, `authorize-retry` takes `expected`, `operation`, the prior `attempt`, a Unix-seconds `validUntil` and `acknowledgeDuplicate` set to true. The original permission must remain valid. A claim consumes this permission once. The next attempt keeps the operation UUID. If the receiver excludes that claim before any send, the original effect remains uncertain and the retry stays spent. A fresh authorization must name the excluded attempt. Dusk checks the earlier ambiguous effect again before sending. Inspect `possibleDuplication` and `confirmedDuplication`.

## 3. Recover a portfolio

Start the same history with `dusk service start DIR HISTORY --paused` to inspect it before allowing new starts. Startup checks ownership and validates the existing SQLite schema and receipt history. A portfolio from the preceding admission-only version upgrades in place. The upgrade preserves original receipts and treats validated legacy intents as unsent. Keep the upgraded store with a compatible service. Never restore an older copy to evade a restriction or clear an uncertain operation.

Notification, startup and periodic checks use the same claim transaction. The writer revalidates the prepared order immediately before the nonblocking local send. Restriction commits and this send share one lock. The service waits for neither a receiver reply nor a provider during a write. During storage trouble it withholds starts and new permission uses. Recover the original receipt and check outstanding restrictions. Memory alone cannot prove control delivery.

The [version 1 wire contract](execution.schema.json) uses one UTF-8 JSON value per line. The receiver announces its host, capabilities and supported responsibilities first. Only the optional capability annotation is inert. The request binds an attempt to the SHA-256 of the service's sorted, compact, slash-preserving JSON encoding of the order. A receiver must serialize durable acceptance and exclusion for that key. An identical redelivery returns the saved disposition. Changed instructions under the same attempt are refused. The local adapter expects private sockets owned by the current user. Same-account processes remain inside the trust boundary.

## 4. Mac setup

Manual startup works with the two SwiftPM executables. **Login startup requires a signed main application bundle** at a stable installed location. The package build alone produces no registered app. The deployment layout uses [this property list](../Deployment/Info.plist) and the two executables from the same build.

```text
Dusk Factory.app/Contents/Info.plist
Dusk Factory.app/Contents/MacOS/dusk-service
Dusk Factory.app/Contents/MacOS/dusk
```

The main executable is `dusk-service`, with bundle ID `org.dusk-factory.service`. Keep the CLI beside it. The deployer is responsible for signing, distributing and installing the background application. With the bundled CLI, the explicit setup commands are `dusk service login status`, `dusk service login enable DIR HISTORY` and `dusk service login disable`. They work without a running portfolio. The unbundled CLI explains why setup is unavailable.

Enabling saves the existing directory and history in the user's private `~/Library/Application Support/Dusk Factory/login.json` and registers the **main app** for subsequent logins. Only the Mac's registration determines whether startup is enabled. Importing a portfolio cannot register it. Check status after any change. If approval is required, use Login Items in System Settings. Disabling registration leaves the running portfolio alone.

Manual and login starts use the same supervisor. It waits for its own child to exit before restarting it after an unexpected signal. Ctrl+C and SIGTERM ask the child to drain and end supervision. A rejected start ends with the child's status. A missing response never triggers takeover.

Manual startup works with login disabled. A paused start keeps its original request ID across recovery. If the receipt already exists, recovery leaves the current pause decision alone. For login startup, the supervisor checks that registration is still enabled and the portfolio reference still matches before each launch.

To request idle sleep prevention, set `preventIdleSleep` to true in the portfolio settings document and apply the change. The default is off. The service checks for current activity and external power, releases its request when either ends or the setting is disabled, and releases it on exit. Display sleep and explicit sleep remain available. No wake is scheduled.
