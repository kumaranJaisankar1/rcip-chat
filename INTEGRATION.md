# How rcip-api and rcip-ux use the chat server

For RCIP developers working on chat. Setting up the server: [README.md](README.md) (local) and
[DEPLOYMENT.md](DEPLOYMENT.md) (SIT, production). Decisions behind this design:
`rcip-ux/docs/adr/0001-stream-chat-membership-mirrors-rcip.md` and
`rcip-ux/docs/adr/0002-chat-on-self-hosted-matrix.md`.

## The flow in one picture

```
1. User opens RCIP ─> rcip-ux ChatProvider calls GET /api/v1/chat/token
2. rcip-api: creates/renames the Matrix user, issues a 1-hour token (no device), returns
   { baseUrl, token, userId, name }
3. rcip-ux: matrix-js-sdk connects to baseUrl with that token and syncs
   (messages, reactions, read receipts, typing go straight between browser and Synapse)
4. RCIP data changes (project staff, CA firm, user deactivated) ─> rcip-api ChatSyncService
   updates room membership in Synapse after the transaction commits
5. New DM / group / attachment ─> rcip-ux calls rcip-api, which checks RCIP's rules first
```

**The rule that drives everything:** RCIP decides who may talk to whom. Users can't create rooms
or invite people in Matrix (the `rcip_policy` module refuses it). Every membership change goes
through rcip-api.

## Local development setup

```bash
# 1. Chat server (this folder)
docker compose up -d
./setup-system-user.sh        # first time only
```

```bash
# 2. rcip-api/.env (git-ignored)
RCIP_MATRIX_URL=http://localhost:8008
RCIP_MATRIX_SERVER_NAME=chat.rcip.local
RCIP_MATRIX_AS_TOKEN=<as_token from synapse-data/rcip-appservice.yaml>
```

3. Run rcip-api and rcip-ux as usual. Open `/chat` (Messages). The sidebar shows **Messages** for
   admin, staff, promoter, professional and group admin roles (`src/config/permission.ts`).
4. To try two users at once, use a normal window and an incognito window. Test unread badges with
   only one tab per user: an open, focused chat marks messages read immediately.

Without the `RCIP_MATRIX_*` settings, chat is off: the token endpoint returns 503, the UI shows
"Chat is connecting or not available", and the rest of RCIP works.

---

## rcip-api

All chat code is in `src/main/java/rera_api/chat/`.

| Class | Responsibility |
|---|---|
| `MatrixClient` | Thin HTTP client for Synapse with the app service token: users, tokens, rooms, members, state |
| `ChatSyncService` | Mirrors RCIP membership into rooms; power levels; freezing; user create/rename/deactivate |
| `ChatService` | Token, "who may I message" rule, direct and group chats, project chat, attachments |
| `ChatController` | REST endpoints under `/api/v1/chat` |
| `ChatMembershipQueries` | SQL for who belongs in which chat (native SQL on purpose: runs outside the request's tenant filter) |

Configuration (`application.properties`): `app.matrix.base-url`, `app.matrix.public-url`,
`app.matrix.server-name`, `app.matrix.as-token`, filled from the `RCIP_MATRIX_*` variables.

### Identifiers

| Thing | Format | Helper |
|---|---|---|
| Matrix user | `@rcip-<users.id>:<server>` | `ChatSyncService.userId(id)`, `rcipId(matrixId)` |
| Contact id (API) | `rcip-<users.id>` | `ChatSyncService.localpart(id)` |
| Channel id | `project-<id>`, `org-<id>`, `dm-<low>-<high>`, `group-<uuid>` | `projectChannelId`, `caFirmChannelId`, `directChannelId` |
| Room | found by alias `#rcip-<channel id>:<server>` | `ChatSyncService.roomId(channelId)` |
| Room metadata | state event `rcip.channel` = `{id, kind, ref, owner}` | `ChatSyncService.channelState(...)` |

The **channel id** is what rcip-api and S3 keys use. The **room id** (`!abc…`) is what the browser
opens. Endpoints that create or find a chat return both: `{channelId, roomId}`.

### Who may post (power levels)

| Level | Who |
|---|---|
| 100 | `@rcip-system`, the room creator. A frozen room requires 100 to post. |
| 50 | Platform admins: may delete anyone's message |
| 10 | Members (default) |
| 0 | Read-only tiers, from `Roles.isReadOnlyTier` (same as `ReadOnlyTierFilter`) |

`ChatSyncService.refreshLevels(room, frozen)` recomputes this from the room's current members.
Pass `null` to keep the room's frozen state. It only writes when something changed.

### Keeping membership in sync

When you change RCIP data that affects who belongs in a chat, call the matching hook **inside the
service method**. Hooks run after the transaction commits, on one background thread:

```java
chatSync.projectChanged(projectId);   // project staff, professionals, promoter logins, archive/restore
chatSync.caFirmChanged(orgId);        // CA firm staff assignments, firm activated/deactivated
chatSync.userChanged(userId);         // user activated/deactivated, role or name changed
```

They're already called from `ProjectService`, `ProjectStaffAssignmentService`,
`ProjectProfessionalService`, `OrganizationService`, `StaffCaFirmAssignmentService` and
`UserService`. **If you add a new way to change any of these, add the hook call.** If you forget,
the chat catches up when the user next fetches a token (at most every 15 minutes per user), or when
someone runs the backfill.

- A failed Matrix call is logged as `[chat-sync] failed, re-run the chat backfill` and never rolls
  back the RCIP change.
- Repair everything: `POST /api/v1/chat/admin/backfill` (platform admin).
- Tests that build these services pass a mocked `ChatSyncService`, which ignores the hooks.

### Endpoints

| Method and path | Purpose |
|---|---|
| `GET /token` | `{baseUrl, token, userId, name}`; token valid 1 hour |
| `GET /contacts?q=` | People the caller may message |
| `POST /channels/direct` `{userId}` | The pair's direct chat (reused); re-adds anyone who deleted it |
| `POST /channels/group` `{name, userIds}` | New ad-hoc group (1–100 people, name 1–80 chars) |
| `POST /channels/{channelId}/members` `{userIds}` | Add people (group creator or platform admin) |
| `DELETE /channels/{channelId}/members/{userId}` | Remove someone (creator) or leave (yourself) |
| `GET /projects/{projectId}/channel` | The project's chat, synced on demand |
| `POST /attachments` (multipart: `channelId`, `file`) | Upload; returns `{path}` to put in the message |
| `GET /attachments/{channelId}/{file}[?download=true]` | Re-checks membership, redirects to a 5-minute S3 link |
| `POST /admin/backfill` | Platform admin: create or repair all project and CA firm chats |

Every endpoint declares `@PreAuthorize`. Write endpoints are also blocked for read-only tiers by
`ReadOnlyTierFilter`. If you add a write endpoint, run `WriteEndpointRoleMatrixTest` and
`UnscopedWriteEndpointTest`.

### Who may message whom

`ChatService.contactIds` / `canTalk`: people who share a project with you, or (CA side) the same CA
firm, plus every platform admin. Platform admins may message any active user. This stops one CA firm
with many unrelated promoters from letting competitors reach each other. Keep it server-side.

### Attachments

- Allowed: PDF, PNG, JPG, JPEG, WEBP, CSV, XLS, XLSX, DOC, DOCX, up to 20 MB (`ChatService.ALLOWED_TYPES`).
- Stored at `chat/<channelId>/<uuid>-<name>` in the `rcip-media` bucket (ap-south-1).
- Downloads use `S3StorageService.presignGet(key, ttl, contentDisposition)`, so the file opens or
  saves under its original name. The two-argument `presignGet` used elsewhere is unchanged.
- Deleting a message doesn't delete the S3 object.

### Adding a new kind of system chat

For example, one chat per form:
1. Add a channel id helper (`form-<id>`) and a `syncForm(id)` in `ChatSyncService`, modelled on
   `syncProject`: name, `kind`, member set from a new `ChatMembershipQueries` query, frozen rule.
2. Add a hook (`formChanged`) and call it from the services that change the form's people.
3. Include it in `backfill()`.
4. Add an endpoint like `GET /projects/{id}/channel` that checks access, syncs and returns `ChannelRef`.
5. Unit test with a mocked `MatrixClient` (see `ChatSyncServiceTest`), and extend `ChatMatrixIT`.
6. In rcip-ux, add the label to `KIND_LABEL` in `Conversation.tsx`.

### Tests

| Test | What it covers | Run |
|---|---|---|
| `ChatServiceTest` | Contacts rule, uploads, downloads, group ownership, power levels | `./mvnw test -Dtest=ChatServiceTest` |
| `ChatSyncServiceTest` | Membership add/remove, admins kept, frozen + read-only levels, no needless writes | `./mvnw test -Dtest=ChatSyncServiceTest` |
| `ChatMatrixIT` | All of the above **against a real Synapse**, plus tokens, unread counts and deactivation | see below |

`ChatMatrixIT` only runs when `RCIP_MATRIX_IT=true`:

```bash
cd rcip-api
export $(grep -E '^RCIP_MATRIX_' .env | xargs)
RCIP_MATRIX_IT=true ./mvnw test -Dtest=ChatMatrixIT
```

---

## rcip-ux

All chat code is in `src/features/chat/`. Library: `matrix-js-sdk` **45.1.0**, pinned.

| File | Responsibility |
|---|---|
| `ChatProvider.tsx` | One connection for the whole app. Exports `ChatProvider`, `useChatClient`, `useEvents`, `useChatUnreadCount` |
| `ChatWorkspace.tsx` | `ChatWorkspace` (the `/chat` page) and `ProjectChat` (one chat, for a page tab) |
| `Conversation.tsx` | Chat header, message list, message actions, composer, `ThreadPanel` |
| `MembersPanel.tsx` | Members, add/remove (group creator), leave group / delete chat |
| `SharedFilesDialog.tsx` | Images and files shared in a chat (whole history) |
| `NewConversationDialog.tsx` | New message, new group, add people |
| `DownloadButton.tsx` | Saves a file without leaving the page |
| `matrix.ts` | Pure helpers (titles, previews, mentions, attachments, dates). Tested in `matrix.test.ts` |
| `api/chat.api.ts` | Calls to rcip-api |

### Where it's mounted

| Place | File |
|---|---|
| `ChatProvider` around the dashboard | `src/app/(dashboard)/layout.tsx` |
| Messages page, `/chat?channel=<channelId>` opens that chat | `src/app/(dashboard)/chat/page.tsx` |
| Project page Chat tab (`ProjectChat`) | `src/app/(dashboard)/admin/project-management/project-form-categories/page.tsx` |
| Sidebar unread badge (`useChatUnreadCount`) | `src/components/ui/sidebar/SidebarNav.tsx` |

### Connection and token

- `ChatProvider` fetches `/api/v1/chat/token` with React Query and refreshes it every 45 minutes
  (tokens last 60). The new token is applied without reconnecting.
- If the token expires anyway (for example a laptop that slept), the SDK emits `SessionLoggedOut`
  and the provider fetches a new token and reconnects.
- `useChatClient()` returns `null` until the first sync completes, or when chat is off. Always
  handle `null`.

### Re-rendering on chat events

The SDK mutates its own objects, so components re-render on events with `useEvents`:

```tsx
const client = useChatClient();
useEvents(room, [RoomEvent.Timeline, RoomEvent.Receipt]);   // re-render when these fire
const title = roomTitle(room, client!.getUserId()!);
```

Room events reach the client only for some types. For unread counts, listen to `ClientEvent.Sync`
on the client, as `useChatUnreadCount` does.

### Showing a chat on another page

```tsx
// Backend: an endpoint that checks access and returns { channelId, roomId } (like GET /projects/{id}/channel).
// Frontend: fetch it, then render the chat once the room has synced.
import { ProjectChat } from "@/features/chat/ChatWorkspace";

<ProjectChat projectId={projectId} />   // existing example to copy
```

To link to a chat from anywhere: `/chat?channel=<channelId>`.

### Message format

| Content | Event |
|---|---|
| Text | `m.room.message`, `msgtype: m.text`, `body`, `m.mentions: {user_ids}` |
| Attachment | `msgtype: m.file` or `m.image`, `body: <name>`, plus `"rcip.attachment": {url, name, size, mimetype}`. There's no Matrix `url` (Synapse stores no files) |
| Reply | `m.relates_to: {"m.in_reply_to": {event_id}}` |
| Thread reply | Sent with a thread id; the SDK adds `rel_type: m.thread` |
| Edit | `m.new_content` + `m.relates_to: {rel_type: m.replace}` |
| Reaction | `m.reaction` with `rel_type: m.annotation` |
| Delete | Redaction (message shows as "This message was deleted") |

Other Matrix clients pointed at this server would show attachments as plain file names only.

### Behaviour to keep in mind

- **Read receipts** are sent only when the chat is open, scrolled to the newest message, and the
  window is visible **and focused**. This is what makes unread badges correct.
- **Unread counts** come from Synapse (`room.getUnreadNotificationCount`). The sidebar total is
  the sum over joined rooms.
- **Scrolling:** the list stays on the newest message as images load; "Jump to latest" shows when
  scrolled up; older messages load when you reach the top.
- **Who may post:** the composer is replaced by a notice when `room.maySendMessage()` is false
  (read-only user or frozen chat).
- **Leaving:** direct and group chats can be left from the members panel. Project and CA firm chats
  can't, because RCIP owns their membership.
- **System user:** `@rcip-system` is hidden everywhere (`isSystemUser`, `chatMembers`).

### Push notifications

Synapse sends each notification to Sygnal (the push gateway next to it), and Sygnal delivers it to
the browser with Web Push. No Firebase. Works on Chrome, Edge and Firefox, and on iPhone/iPad
(iOS 16.4+) only when RCIP is added to the Home Screen and opened from there, over HTTPS.

| File | Responsibility |
|---|---|
| `public/sw.js` | Shows the notification (sender as title in direct chats, chat name in named ones), one per chat; a tap opens `/chat?room=<room id>` |
| `push.ts` | Platform-independent core: the `PushTransport` interface, registering the device with Synapse (`enablePush`, `refreshPush` after each token refresh since Synapse ties a pusher to its token, `disablePush` from Settings and on sign-out), the shared state (`unsupported` / `ask` / `blocked` / `off` / `on`), and `pushErrorMessage` |
| `webPush.ts` | The browser/PWA transport: service worker, VAPID, the `Notification` API. The only browser-specific push code |
| `NotificationsOffer.tsx` | Dashboard banner after sign-in, Messages header button, and the Settings → Chat notifications switch. Reads only `push.ts`, so it works unchanged on any transport |

rcip-ux settings (build time, per environment):

| Variable | Value |
|---|---|
| `NEXT_PUBLIC_CHAT_VAPID_KEY` | The VAPID public key `setup.sh` / `setup-push.sh` printed for that chat server. Unset: push is off and hidden. |
| `NEXT_PUBLIC_CHAT_PUSH_GATEWAY_URL` | Optional. The address **Synapse** reaches Sygnal at; the browser never calls it. Default `http://sygnal:5000/_matrix/push/v1/notify`, right for this repo's docker-compose on any host. Change it only if Sygnal runs elsewhere, and allow that address in `ip_range_whitelist` in `homeserver.yaml`. |

Things to know:

- **Permission needs a tap**, so it is asked from the banner, the header button or Settings, never on
  page load. iOS also refuses a subscription that doesn't follow the tap closely: the service
  worker is registered in advance (`preparePush`).
- **Sign-out unsubscribes** this browser, so the next person on it doesn't get the previous user's
  notifications.
- **Which messages notify** follows Matrix's default push rules: direct chats, mentions and group
  messages; not your own. Group messages are sent as low priority, which iOS may delay.
- `smoke-test.sh` checks that Synapse reaches Sygnal. The iOS Simulator refused web push
  subscriptions from `http://localhost` in testing; use a real iPhone on HTTPS.

#### The Capacitor app (planned)

Web Push doesn't work inside a Capacitor app (the iOS web view has no service-worker push), so the
app uses native push: APNs on iOS, FCM on Android. Only the transport and Sygnal's config change;
`push.ts`, the UI, Synapse and the gateway URL stay as they are.

1. **rcip-ux:** add `@capacitor/push-notifications` and a `nativePush.ts` implementing `PushTransport`:
   `permission()` from `checkPermissions()` (`granted` / `denied` / `prompt`), `subscribe()` =
   `requestPermissions()` + `register()` and resolve with the token from the `registration` event,
   `current()` = the saved token. It returns `{ appId: "com.rcip.ios" | "com.rcip.android",
   pushkey: <token>, data: {} }`. In `push.ts`, pick it with `Capacitor.isNativePlatform()`.
   On a notification tap (`pushNotificationActionPerformed`), open `/chat?room=<room_id>`.
2. **Sygnal (`sygnal-data/sygnal.yaml`):** add one app per platform, next to `com.rcip.web`:
   ```yaml
   com.rcip.ios:
     type: apns
     keyfile: /data/apns_key.p8      # Apple Developer → Keys → APNs key
     key_id: <key id>
     team_id: <team id>
     topic: <iOS bundle id>
     platform: production            # sandbox for development builds
   com.rcip.android:
     type: gcm
     api_version: v1
     project_id: <Firebase project id>
     service_account_file: /data/firebase-service-account.json
   ```
   Android push goes through Firebase Cloud Messaging; that is the only place Firebase is needed.
3. **Chat server host:** allow outbound 443 to `api.push.apple.com` and `fcm.googleapis.com`
   (`oauth2.googleapis.com` too, for the FCM v1 token), and keep the key files in `sygnal-data/`
   (git-ignored, backed up).

### Tests and checks

```bash
cd rcip-ux
npx vitest run src/features/chat     # chat helpers
npx tsc --noEmit -p .                # types
npx eslint src/features/chat         # lint (React Compiler rules are on)
```

The lint rules forbid `setState` directly inside effects. To reset state when the chat changes,
give the component a `key` (as `ChatWorkspace` does with `OpenChat key={room.roomId}`).

---

## Using the same chat server for another application

One Synapse can serve several applications. Each gets its own **prefix** (RCIP uses `rcip-`), its
own **backend identity** (an app service file and token), and its own membership rules in its own
backend. The example below adds an application called **crm**.

**RCIP needs no changes.** Its code only ever touches `@rcip-*` users and `#rcip-*` chats, so it
ignores other applications' users and chats.

### Shared server or a separate one?

| | One shared server | A separate server per application |
|---|---|---|
| Cost and upkeep | One server to run, back up and upgrade | One stack each (still small) |
| Isolation | **Weaker.** Every application's backend token is a server admin and could read the other applications' chats | Complete |
| One app overloading the server | Slows the others | No effect on the others |

Share one server when the applications belong to the same company and team and hold similar data.
Use a separate server (another copy of this folder, set up with [DEPLOYMENT.md](DEPLOYMENT.md)) for
another client's application, or when a client asks where their data lives.

### 1. Chat server (in this folder)

> Steps 1c and 1d change files that are currently written for RCIP only. They are **not done yet**;
> make them before adding the first extra application. RCIP keeps working the same afterwards.

**a. New backend identity.** Create `synapse-data/crm-appservice.yaml` with fresh random tokens:

```bash
AS=$(openssl rand -hex 32)      # the app's token (its backend uses it)
HS=$(openssl rand -hex 32)      # required by Synapse; unused, as Synapse never calls the backend
cat > synapse-data/crm-appservice.yaml <<EOF
id: crm
url: null
as_token: "$AS"
hs_token: "$HS"
sender_localpart: crm-system
rate_limited: false
namespaces:
  users: []                      # keep empty, or unread counts stay at 0
  aliases:
    - exclusive: true
      regex: "#crm-.*:SERVER_NAME_REGEX"
  rooms: []
EOF
chmod 600 synapse-data/crm-appservice.yaml
echo "CRM_MATRIX_AS_TOKEN=$AS"
```

`openssl rand -hex 32` prints a new random 64-character value each time. Use new values for every
application and every environment, and make `as_token` and `hs_token` different. Read a token again
later with `grep '^as_token' synapse-data/crm-appservice.yaml`. `SERVER_NAME_REGEX` is your server
name with dots escaped, for example `chat\\.rcip\\.local`.

**b. `synapse-data/homeserver.yaml`:** register the file and allow the new system user:

```yaml
app_service_config_files:
  - /data/rcip-appservice.yaml
  - /data/crm-appservice.yaml

modules:
  - module: rcip_policy.RcipPolicy
    config:
      system_users:                       # was: system_user: "@rcip-system:SERVER_NAME"
        - "@rcip-system:SERVER_NAME"
        - "@crm-system:SERVER_NAME"
```

**c. `synapse-modules/rcip_policy.py`:** accept a list of system users (change together with b, or
Synapse won't start):

```python
# __init__
self.system_users = set(config["system_users"])            # was: config["system_user"]

# parse_config
if not config.get("system_users"):
    raise ValueError("rcip_policy needs system_users")

# _only_system
return NOT_SPAM if user_id in self.system_users else Codes.FORBIDDEN
```

**d. `setup-system-user.sh`:** take the application name as an argument instead of the fixed
`rcip` (lines 9, 13, 15 and 19):

```bash
APP=${1:-rcip}
AS_TOKEN=$(sed -n 's/^as_token: "\(.*\)"/\1/p' "synapse-data/$APP-appservice.yaml")
# and use "$APP-system" for the username and in the UPDATE ... WHERE name = '@$APP-system:$SERVER'
```

**e. Apply:**

```bash
docker compose restart synapse
./setup-system-user.sh crm
./smoke-test.sh                 # checks the server still works for RCIP
```

**f. Optional, `ketesa-config.json`:** protect the new users in the admin UI too:
`"asManagedUsers": ["^@rcip-.*:SERVER_NAME_REGEX$", "^@crm-.*:SERVER_NAME_REGEX$"]`.

### 2. The new application's backend

If it's Spring Boot, copy `rcip-api/src/main/java/rera_api/chat/`. `MatrixClient.java` needs no
changes. If it's another language, write the same small client: it needs only the HTTP calls in
`MatrixClient.java` (create user, token, resolve alias, create room, add/remove member, read/write
room state, list a user's rooms, deactivate).

| File | Change |
|---|---|
| `ChatSyncService.java` `USER_PREFIX` | `"rcip-"` to `"crm-"`: users become `@crm-<id>`, chats `#crm-<channel>` |
| `ChatSyncService.java` `CHANNEL_STATE` | `"rcip.channel"` to `"crm.channel"` (the frontend must match) |
| `ChatSyncService.java` `syncProject` / `syncCaFirm` | The app's own system chats (e.g. `syncDeal`), or remove them if it has only direct and group chats |
| `ChatMembershipQueries.java` | Who belongs in which chat, from the app's own tables |
| `ChatService.java` `contactIds` / `canTalk` | The app's "who may message whom" rule |
| `ChatSyncService.java` `level(...)` | The app's roles: who is read-only, who moderates |
| `ChatService.java` `ALLOWED_TYPES`, `key(...)` | Allowed file types; the app's own S3 bucket and prefix |
| `ChatController.java` | Same endpoints; paths and role checks per the app's security |
| The app's services | Call the sync hooks wherever the app changes who belongs in a chat |

Settings: the **same** server, the app's **own** token.

```
CRM_MATRIX_URL=http://localhost:8008                     # same server
CRM_MATRIX_PUBLIC_URL=https://chat.rcip.example.com      # same public address
CRM_MATRIX_SERVER_NAME=chat.rcip.local                   # same server name
CRM_MATRIX_AS_TOKEN=<as_token from crm-appservice.yaml>  # different token
```

### 3. The new application's frontend

If it's React, copy `rcip-ux/src/features/chat/`. `ChatProvider.tsx`, `Conversation.tsx`,
`ChatWorkspace.tsx`, `SharedFilesDialog.tsx`, `DownloadButton.tsx` and `NewConversationDialog.tsx`
work as they are, apart from imports.

| File | Change |
|---|---|
| `matrix.ts` `isSystemUser` | `"@rcip-system:"` to `"@crm-system:"` (hides the system user) |
| `matrix.ts` `channelInfo` | `"rcip.channel"` to `"crm.channel"` (must match the backend) |
| `matrix.ts` `ATTACHMENT_KEY` | `"rcip.attachment"` to `"crm.attachment"` (optional) |
| `api/chat.api.ts` `rcipUserId` | Regex `^@?rcip-` to `^@?crm-` (renaming it `appUserId` is clearer) |
| `api/chat.api.ts` | API paths, if the backend doesn't use `/api/v1/chat` |
| `MembersPanel.tsx` `canManage` | `` `rcip-${…}` `` to `` `crm-${…}` `` (group creator check) |
| `Conversation.tsx` `KIND_LABEL` | The app's chat kinds |
| The app's layout and sidebar | Mount `ChatProvider`; add a Messages page and unread badge |

### Things to know

- **Users are separate per application.** The same person in RCIP and CRM is two chat users
  (`@rcip-12`, `@crm-40`) and can't message across apps. Linking them needs a shared identity,
  which is a larger design change.
- **Choose the prefix once.** It becomes part of every user and chat id.
- **Keep every `as_token` secret.** Anyone holding one can act as any user of that application.

---

## Known limits

- Push notifications aren't tested on a real iPhone yet (see "Push notifications" above).
- No link previews, message pinning, flagging or message search.
- Messages are not end-to-end encrypted.
- `matrix-js-sdk` logs "Missing default global override push rule …" in the console. It's
  harmless: Synapse replaced those rules with newer mention rules.
- Ketesa shows an error in a room's "Creator" field for room version 12. The rest of its pages work.
