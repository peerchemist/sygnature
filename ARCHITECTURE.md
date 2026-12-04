# Sygnature ROAST messaging architecture

Sygnature supports room enrollment, DKG, group transitions, and threshold
signing for transactions and messages. Client, room, and coordinator state are
persisted.

UTXO reservations are local to each wallet. A DKG key becomes available only
after every participant acknowledges it, and broadcast inputs remain reserved
until an ElectrumX snapshot no longer lists them.

## 1. Topology and responsibilities

Each participant client maintains an authenticated Iroh connection to one
coordinator. Participants do not gossip signing proposals directly to one
another.

```text
                         Iroh/QUIC
 Participant A  ─────────────────────────┐
                                        │
 Participant B  ────────────────────────┼── Coordinator
                                        │      ├── group/session state
 Participant C  ────────────────────────┘      ├── event fan-out
                                               └── ROAST coordination
```

The coordinator:

- authenticates participants and associates each connection with exactly one
  finalized group;
- validates incoming requests before making them visible to the group;
- keeps the active DKG, signing-round and completed-signature state;
- pushes events to connected participants;
- includes still-active state in the login snapshot of a reconnecting client;
- selects ROAST rounds, verifies signature shares and aggregates completed
  signatures.

Hosting the coordinator does not constitute a signing approval. A host that is
also a signer runs a separate local participant client and counts once.

The coordinator is trusted for availability and message delivery, but not for
proposal integrity. It may observe, delay, omit or stop forwarding a proposal.
It cannot change a correctly signed proposal without invalidating the creator's
signature. There is currently no direct client-to-client fallback.

## 2. Iroh connection and identity

Noosphere uses Iroh's QUIC connection with the ALPN
`noosphere/roast-cbor/1`. Iroh may establish a direct route or use a configured
relay; that choice does not change the application wire format.
Unauthenticated public-feed polling uses the separate
`noosphere/public-feed-cbor/1` ALPN.

When Sygnature starts a coordinator, it derives the Iroh endpoint secret from
the validated wallet BIP-39 seed using the domain-separated path
`m/83696968'/128169'/32'/index'`. The setup records the non-secret derivation
index and expected endpoint ID. Reusing the same seed and index recreates the
same transport identity. The invitation supplies the pinned coordinator endpoint
ID for Iroh discovery, and the client verifies the remote identity when
establishing the connection.

The Iroh endpoint identity and the ROAST participant authentication key have
different roles:

- the endpoint identity authenticates the coordinator transport endpoint;
- the participant key authenticates a member of the finalized ROAST group;
- FROST key shares authorize threshold signing and are separate from both.

Participant authentication is a challenge/response exchange. The client first
sends the group fingerprint, participant ID and domain protocol version. It
then signs the returned challenge with its participant authentication key. Only
after successful authentication may the connection start a group session.

Before that finalized group session exists, a new setup can use the separate
`noosphere/roast-enrollment-cbor/1` protocol. The host persists room state and
issues participant-bound, expiring invitations. A joining participant proves
control of the expected authentication key while redeeming its invitation.
Room-based hosts run an `IrohServer` in the root isolate and start their local
signer in the Noosphere worker after the room fills and the roster freezes. The
same server handles enrollment and serves the frozen group. Direct-group hosts
run the embedded coordinator in the worker. After an unexpected room server
exit, Sygnature retries with delays of 2, 10 and 30 seconds. A minute of stable
serving resets the retry budget. Room state survives a restart, and Sygnature
reconciles interrupted invitation redemption against the saved enrollment state.

The coordinator address may be replaced without changing the participant group
or FROST key, but only after pending signing operations and nonce records have
been reconciled. Membership or threshold changes instead create a successor
group. A canonical transition proposal binds the source group, successor room
and roster, target key plan, approved DKG details and migration policy. The
successor DKG is accepted only when it matches that approved plan, and
Sygnature persists transition approvals and progress.

## 3. Streams on one connection

Noosphere uses two stream patterns over the same Iroh connection.

### RPC streams

Every RPC opens a new bidirectional QUIC stream:

```text
client                                  coordinator
  │ openBi()                                 │
  │── operation varint + request CBOR ───────►│
  │ finish sending                           │
  │◄─ status varint + response CBOR ─────────│
  │ stream closes                            │
```

The core Noosphere client and server libraries have generic defaults of 32
concurrent streams. The Flutter adapter deliberately narrows these defaults:

- `ClientNodeOptions` permits two concurrent RPC streams. One domain operation
  can be in flight while a session-extension, acknowledgement or other control
  RPC still makes progress.
- `EmbeddedServerOptions` accepts four simultaneous streams per client
  connection. This includes the long-lived event stream, the client's two RPC
  streams and one transition/cleanup slot.

The client limit counts RPC streams only; the server limit counts every stream
on that connection. Both remain configurable. The independent server limit
protects the coordinator from a faulty or hostile client that ignores the
client-side limit. Authentication RPCs use the authentication timeout; other
RPCs use the normal RPC timeout.

### Session event stream

After challenge authentication, the client opens one long-lived bidirectional
stream:

```text
client                                  coordinator
  │── StartSession ─────────────────────────►│
  │◄─ SessionStarted(session ID, snapshot) ──│
  │◄─ EventMessage ──────────────────────────│
  │◄─ EventMessage ──────────────────────────│
  │                 ...                      │
  │ close connection                         │
```

The snapshot and live stream form one logical state feed. The server subscribes
the session to queued/live events before writing the snapshot, preserving the
snapshot boundary without a separate `Ready` message.

## 4. Wire encoding layers

Noosphere uses concrete typed messages encoded as restricted,
deterministic CBOR. Each message is a definite-length map with stable
nonnegative integer keys. Most cryptographic domain objects keep their
deterministic Noosphere/coinlib binary representation and are carried unchanged
as CBOR byte strings.

```text
Iroh QUIC stream
├── operation/status QUIC varint
└── concrete deterministic CBOR body, delimited by FIN
    └── byte-string fields
        └── Noosphere domain binary encoding
            └── transaction, keys, commitments, signed details, ...
```

RPC request and response bodies are delimited by stream FIN and do not carry a
message-length prefix. Only the persistent session stream frames its
`SessionStarted` and `EventMessage` records, using QUIC-varint lengths so an
incremental decoder can handle arbitrary transport chunks.

The CBOR ALPNs are incompatible with the former protobuf ALPNs and do not serve
the old encoding. Signer, enrollment and public-feed peers must therefore be
upgraded together. The login domain `protocol_version` remains separate from
the ALPN wire version.

The CBOR profile follows RFC 8949 core deterministic ordering and uses shortest
integer and length encodings. It permits only integers, byte and UTF-8 strings,
arrays, maps and booleans. Decoding rejects duplicate, unknown or out-of-order
map keys, unknown enum values, nonminimal or indefinite encodings, tags,
floating-point values, nulls and trailing bytes. Required fields are present
even for default values, while absent optional fields are omitted.

### Size limits

The default `maxMessageLength` is 1 MiB (1,048,576 bytes) on both client and
server. It bounds a FIN-delimited CBOR body and each persistent record. The
effective limit is the smaller of the client and server configurations.

The coordinator also reserves space in future session snapshots when admitting
new signing requests, DKG requests and encrypted share events. The default
snapshot budget is 1 MiB per group. A request can fit in one RPC and still be
rejected if its state would exceed the snapshot budget.

The signed request explanation in `SignaturesRequestDetails.message` is
separately limited to 1 KiB (1024 UTF-8 bytes). Constructors enforce the limit
before signing, and decoders enforce it before exposing the proposal. This is
not a 1 KiB limit on the complete request: transaction data, prevouts,
group-key information, commitments, expiry and signatures may legitimately
make the request larger. Both peers still enforce the independent 1 MiB
transport limit.

## 5. CBOR transport messages

Each `RoastOperation` or `EnrollmentOperation` ID selects one concrete typed
request and response pair. QUIC stream ownership correlates the pair; response
status `0` carries the success type and status `1` carries `ProtocolError`.
Signature creation uses this deterministic CBOR map:

```text
1: sid                 byte string
2: keys                array of byte strings
3: signed_details      byte string
4: commitments         array of byte strings
```

These byte strings are opaque to CBOR. After CBOR parsing, the connection
handler passes each byte sequence to its specific Noosphere domain decoder.
CBOR therefore provides transport structure, strict types and field framing,
but does not replace the internal transaction, FROST or proposal encodings.

Server-to-client events use an `EventMessage` discriminator and one concrete
typed payload, equivalent to:

```text
EventMessage
  event variant
    signatures_request
    signature_new_rounds
    signatures_complete
    ...
```

Unknown selections are protocol errors rather than arbitrary application data.

## 6. Domain binary parsing

Noosphere domain values implement coinlib's `Writable` interface. Writers emit
fields in a fixed order. Readers must consume the same order using
`BytesReader`. Common conventions include:

- fixed-size identifiers: 32 bytes;
- compressed public keys: 33 bytes;
- Schnorr signatures: 64 bytes;
- booleans: one byte (`0` or `1`);
- counts for many collections and maps: unsigned 16-bit integers;
- times: unsigned 64-bit Unix time in milliseconds;
- strings: UTF-8 length-prefixed byte slices;
- nested writable vectors: a length followed by individually length-prefixed
  domain byte strings.

`Signed<T>` is encoded as the exact bytes of `T` followed by a 64-byte Schnorr
signature. The signature is calculated over `T.sigHash`, not over the outer
CBOR representation. The CBOR migration therefore does not change the domain
signature; changing any byte of the domain object does.

`SignaturesRequestDetails` is encoded in this order:

```text
uint16                    required-signature count
SingleSignatureDetails[] required signatures
SignatureMetadata         type byte followed by type-specific data
Expiry                    uint64 timestamp
Message length            canonical CompactSize integer
Message                    UTF-8 bytes
```

Its tagged hash covers this entire encoding. The proposal/request ID is the
first 16 bytes of that hash. `Signed<SignaturesRequestDetails>` appends the
creator's 64-byte Schnorr signature. Consequently, the required signatures,
metadata, expiry and explanation are all bound to both the creator signature
and proposal ID.

Parsing is intentionally layered:

1. decode the operation or response-status QUIC varint;
2. read the FIN-delimited body, or one QUIC-varint-length session record;
3. validate and decode the concrete deterministic CBOR map selected by the
   operation;
4. route the `EventMessage` discriminator for persistent events;
5. extract CBOR byte-string fields;
6. invoke the exact domain `fromBytes`/`fromReader` decoder;
7. validate lengths, ranges, expiry and object relationships;
8. verify the participant signature against the group manifest;
9. apply the state transition or expose a validated application event.

Wire version 1 deliberately rejects unknown CBOR fields and variants. Both wire
and domain extensions need an explicit compatibility decision, versioning and
a registered decoder.

Public-feed checkpoint signatures cover the CBOR-specific context
`noosphere/public-feed/checkpoint/cbor/v1`, followed by a zero byte and the
canonical page bytes. Noosphere rejects legacy protobuf checkpoints and
coordinator snapshots that contain the old public-feed representation.

## 7. Signed request explanation and metadata

`SignaturesRequestDetails` has two application-facing review channels:

- a closed registry of typed `SignatureMetadata`; and
- a free-form UTF-8 explanation in `message`, limited to 1024 bytes.

The supported metadata types are empty metadata, Taproot transaction metadata
and versioned signed-message metadata. Embedded unknown metadata is rejected;
Sygnature also marks any unsupported decoded type as unapprovable. Transaction
metadata binds the transaction and per-input signing details. Message metadata
binds a versioned text payload to one untweaked BIP-340 signature request.

The explanation is included in the deterministic proposal bytes, proposal ID
and creator signature. Changing it creates a different request and requires new
approvals. It is review information only: the final aggregate signature still
signs the transaction sighash or signed-message digest, so the explanation is
not committed on-chain and is not part of the portable signed-message result.

There is no structured URL/reference request-context format in the current
protocol. Such a format would require a new registered, versioned and bounded
metadata codec rather than application-defined unknown metadata.

## 8. Signature-request distribution

The complete online flow is:

```text
Creator                  Coordinator                 Other participants
   │                          │                                │
   │ requestSignatures RPC    │                                │
   │ signed proposal +        │                                │
   │ keys + commitments       │                                │
   │─────────────────────────►│                                │
   │                          │ validate session, group,       │
   │                          │ keys, expiry, duplicate ID,    │
   │                          │ creator signature              │
   │                          │                                │
   │                          │ store SignaturesCoordination   │
   │                          │ state and creator commitments  │
   │                          │                                │
   │                          │── SignaturesRequestEvent ─────►│
   │◄── RPC success ──────────│                                │
   │                          │                    verify creator signature
   │                          │                    parse/display metadata and message
```

The coordinator sends the initial request event to every currently active
session in the authenticated group except the originating session. The creator
has already installed its local state after the RPC succeeds. The event contains
the original `Signed<SignaturesRequestDetails>`; the coordinator does not
reconstruct or re-sign it.

Each receiving client:

- verifies that the claimed creator is another member of its configured group;
- verifies the creator's Schnorr signature over the exact proposal bytes;
- checks expiry and duplicate request state;
- checks that it owns the requested group keys;
- parses and validates the transaction and recognized metadata version;
- emits an application-level incoming-request event for review.

Rejecting or accepting a request sends a new RPC to the coordinator. Signing
round events normally refer to the established proposal by its 16-byte request
ID and carry only the commitments or shares required for that round; the full
proposal is not repeated in every round. The coordinator sends round-start
events only to participants selected for that ROAST round. On completion, it
stores the aggregate signatures and notifies the participants. Every
participant independently verifies and assembles a completed transaction, so
any participant can broadcast it. The request creator's active send flow
broadcasts automatically, while every participant can explicitly broadcast a
saved copy.

## 9. Offline clients, buffering and reconnect

For a connected session, the coordinator pushes events through the long-lived
session stream. If consumption is temporarily paused, the current server keeps
up to 100 events in that session's ring buffer. A lost stream ends the session;
the buffer is not a durable queue.

An offline participant is recovered through state reconciliation rather than
event replay. After it authenticates again, `SessionStarted.snapshot` contains:

- currently online participants;
- outstanding DKG requests;
- unexpired signature requests, including their original signed details;
- cancellation records retained through the original request expiry;
- signing rounds in which this participant is expected to act;
- completed signatures not yet acknowledged;
- pending encrypted secret-share events.

The client validates and installs the snapshot before consuming later records
from the same stream. There is no separate wire-level `Ready` message. The
server establishes its internal ready phase before it writes `SessionStarted`
and the queued/live events that follow it.

While a signer is connected, Sygnature requests a signing snapshot immediately
after startup and every minute by default. The `getSigningSnapshot` RPC queues
a correlated event on the existing session stream with pending signing requests
and cancellations. The signer reconciles those records with local state to
recover missed events without reconnecting. If the coordinator reports that
it does not support catch-up, Sygnature waits until reconnect to try again.

Live connections and their event buffers are transient. DKG requests, signing
requests and rounds, signing cancellations, completed signatures and encrypted
secret-share state are stored in a versioned `ServerStateSnapshot`. Sygnature
stores that snapshot durably for each setup. After coordinator restart, clients
reconnect and reconcile through a new login snapshot. A nonce-bearing signing
operation with an unconfirmed outcome is unsafe to replay. If its request
reappears after reconnect, the signer rejects the request.

## 10. Security properties and limits

The design provides:

- an encrypted, authenticated Iroh/QUIC connection to a pinned coordinator;
- group-member authentication independent of the transport identity;
- creator authentication and proposal integrity through a Schnorr signature;
- deterministic proposal IDs derived from the exact proposal bytes;
- independent verification by every signing client;
- durable coordinator protocol state and durable participant nonce state;
- bounded transport messages and bounded signed request explanations.

It does not provide:

- confidentiality of proposal metadata or explanations from the coordinator
  or other group participants;
- proof that the coordinator delivered a proposal to every participant;
- availability when the coordinator is offline;
- cross-peer coordination of UTXO reservations;
- structured binding of external documents or URLs;
- on-chain commitment to the human-readable request explanation.

The coordinator must never be the sole validator. Each participant validates
prevouts, wallet/key/path ownership, outputs, change, fee, network, sighash
policy, Taproot tweaks, metadata and request explanation before authorizing its
signature share.

### Mobile public-feed notifications

Mobile background delivery is deliberately separated from the encrypted
wallet and private ROAST transport. The public-feed store contains only the
pinned coordinator address, the unguessable feed capability, signed event
cursor/state and notification bookkeeping. Android WorkManager and iOS
`BGAppRefreshTask` open that store directly, fetch a signed page from the
pinned coordinator and post a generic local notification. They do not open the
wallet vault, restore signer state or start a coordinator.

The implemented iOS delivery paths are foreground polling and best-effort
`BGAppRefreshTask` polling. Sygnature requests APNs registration after
notification authorization. Push delivery still requires a device-token handoff
and a provider that associates the token with an opaque wake-up registration.
The provider holds the APNs credentials. A future alert payload can use
this shape.

```json
{
  "aps": {
    "alert": {
      "title": "Wallet activity",
      "body": "Open Sygnature and unlock your wallet to review current requests."
    },
    "sound": "default"
  }
}
```

The payload must not include a group, wallet, request, transaction, signer,
coordinator address, feed capability or approval action. Opening an alert brings
the app to the foreground, where the normal poller reads signed public events.
Users unlock the wallet to review the request itself.

Android and iOS use `workmanager` with top-level Dart dispatchers retained by
callback handle. The iOS worker carries no feed credentials in its input. Its
stable `network.noosphere.sygnature.public-feed` task requests a 15-minute
initial delay and is resubmitted with an hourly earliest-start hint. No active
subscriptions means the pending task is cancelled. iOS enables `fetch`
background mode and no `processing` mode.

iOS chooses whether and when to run an app-refresh task. Both durations are
scheduling hints, and refresh will not relaunch an app the user force-quit.
Foreground polling remains active while Sygnature is open, so correctness never
depends on either APNs or background execution.

The iOS callback budgets approximately 18 seconds including dependency startup,
fetches at most three pages with one page per feed, and limits each connection
to five seconds. A persisted next-feed key provides fairness across engine and
process restarts. The internal budget stops new work before the normal iOS
expiration window, while the durable lease and atomic cursor/outbox boundary
make interruption recoverable. Transient failures retain per-feed backoff. A
committed outbox entry always reuses its notification ID until delivery is
acknowledged.

Only local notifications and the public-feed storage channel are registered
natively in the iOS background engine. The locked `path_provider_foundation`
2.6.0 uses Dart FFI and its Dart registrant, so there is no native path-provider
plugin to register. Iroh/QUIC and coinlib are initialized without bootstrapping
the wallet. Physical-device validation of the headless engine remains necessary.

On iOS the public Hive files are created in `Application Support/public-feed`.
That directory and existing public-feed files use
`completeUntilFirstUserAuthentication`; newly created lock, Hive and compaction
files inherit the directory protection. The encrypted wallet vault is separate.
This permits refresh after the first device unlock following a reboot, including
while the screen is subsequently locked. Before that first unlock, unavailable
storage is an expected infrastructure failure.

### Durable state boundaries

Sygnature stores all security-critical ROAST state in encrypted durable
storage. Participant state includes FROST keys, nonces, prepared operations and
rejected requests. During DKG, Noosphere exports each opaque Frosty round state
before submitting its commitment or shares. Sygnature atomically replaces that
blob in the encrypted ROAST Hive database, imports it after signer restart, and
deletes it immediately after a successful import or when it detects that the
blob no longer belongs to an active DKG. Completion and rejection events also
delete any remaining blob. Each blob has an inner
XChaCha20-Poly1305 envelope under a `dkg-recovery-v1` key derived from the ROAST
database key. Its authenticated data binds the envelope version, setup ID and
DKG name, so Hive corruption, record substitution and cross-setup replay fail
authentication before Noosphere sees plaintext. Host state includes room
enrollment and the versioned Noosphere server snapshot. Creator-side
transaction operations are keyed by
`setupId:requestId` and include the exact proposal, unsigned transaction data,
reserved outpoints, expiry, aggregate signatures, signed bytes and broadcast
outcome.

This persistence makes a completed signature or uncertain broadcast
recoverable without creating a new proposal or signing different bytes. It does
not make live connections durable. It also does not distribute local UTXO
reservations to other participants, so every signer must independently reject
unknown, unavailable or locally reserved inputs during approval.

## 11. Implementation source map

The behavior described above is defined primarily in:

- `lib/controllers/wallet_controller_roast_setup.dart`
- `lib/controllers/wallet_controller_signing.dart`
- `lib/controllers/wallet_controller_sync.dart`
- `lib/models/group_transition.dart`
- `lib/models/roast_signing_operation.dart`
- `lib/services/roast/roast_runtime_manager.dart`
- `lib/services/roast/roast_runtime_rooms.dart`
- `lib/services/roast/roast_runtime_signing_mapper.dart`
- `lib/services/android_public_feed_work.dart`
- `lib/services/public_feed_notifications.dart`
- `lib/services/public_feed_poller.dart`
- `lib/storage/public_feed_store.dart`
- `lib/storage/roast_storage.dart`
- [Noosphere 0.7.5](https://github.com/peerchemist/noosphere/tree/0.7.5)
  - `packages/noosphere_protocol/spec/CBOR_WIRE.cddl`
  - `packages/noosphere_protocol/lib/src/wire/cbor_codec.dart`
  - `packages/noosphere_protocol/lib/src/wire/messages.dart`
  - `packages/noosphere_protocol/lib/src/wire/framing.dart`
  - `packages/noosphere_protocol/lib/api/`
  - `packages/noosphere_client/lib/src/iroh/`
  - `packages/noosphere_server/lib/src/iroh/`
  - `packages/noosphere_server/lib/src/server/`
