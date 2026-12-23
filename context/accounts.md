# Accounts

Several accounts can be signed in on a device. One is active at a time, and
switching reloads the app. There is no second client running in the background,
so an inactive account neither syncs nor notifies.

## Where things are kept (`cinny/src/app/state/accounts.ts`)

```
prinny.activeAccount                        the account a new tab opens
prinny.account:@alice:one.example|session   her session: tokens, device, `stores`
prinny.account:@alice:one.example|profile   name and small picture, for the list
prinny.account:@alice:one.example|<key>     drafts, read markers, unsent messages...
settings, mediaVolume, ...                  the device's, shared by every account
```

Anything that belongs to an account goes through `accountStorage`, never
`localStorage` directly. The atoms from `atomWithLocalStorage` already do.

A tab picks its account once, as `accounts.ts` loads, and keeps it until it
reloads. So a tab that has not followed a switch yet still writes to the account
it shows. Other tabs reload when `prinny.activeAccount` changes
(`followActiveAccount`).

## Databases

| `stores` | Who | Sync | Encryption |
|---|---|---|---|
| `default` | The session from before there could be a second account | `web-sync-store` | the SDK's default, or per device after a mismatch |
| `own` | Every sign-in since | `web-sync-store:<user>:<device>` | `matrix-js-sdk:<user>:<device>` |

`accountDatabases(session)` names a session's databases and nobody else's. Use
it for every delete.

## Ending a session

Log out, the splash's Logout, a logout by the server and Deactivate Account all
end in `endSession`. It removes one account and opens the next; only the last
one clears the device. After a logout by the server the sign-in page opens for
that account, with the reason, and the card lists it as signed out.

Deletes are done twice: at logout, and on the next load before a client starts
(`client/databaseDeletes.ts`). An open connection can block the first, and a
client still starting behind an error screen creates the database again.

## Signing in to an account that is already here

The new device is logged out and the account opens. Replacing the old device
would delete encryption keys that may exist nowhere else.

## Limits

- The desktop shell takes one homeserver origin per run (`set_homeserver_origin`
  is write-once, for safety). After switching to an account on another server,
  pictures in notifications are fetched under the rules for public addresses. A
  homeserver whose name resolves to a LAN address shows none until a restart.
- A call ends when its tab switches, or follows another tab's switch.

## Checking it

`design/checks/live/accounts.mjs <dist> <settings|splash|server|deactivate|tabs>
[first|second]`: two accounts and an encrypted room; one leaves by that path and
the other must still read everything.
