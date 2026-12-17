# BlinkPay Flutter Mobile App Demo

A reference implementation of [Blink Payments](https://www.blinkpay.co.nz) in a mobile app. It is written in Flutter, but the patterns are the same for React Native, Swift, Kotlin or any other mobile framework: a backend that holds the credentials and owns the order, the Blink Payments **gateway flow** opened in the system's in-app browser, a custom-scheme return to the app, and outcome handling that waits for the bank instead of guessing.

| Project | Directory | Purpose |
|---|---|---|
| **Flutter app** | Root (`lib/`) | Shopping cart UI: starts a payment, opens the gateway, tracks the outcome |
| **Backend** | `server/` | Dart Shelf server: holds the Blink Payments credentials, prices the order, creates consents and payments |

This is a reference implementation, not an SDK. Read the code, then build the same thing into your own app and backend.

## Quick Start

```bash
git clone https://github.com/BlinkPay/BlinkPay-Flutter-Demo.git
cd BlinkPay-Flutter-Demo
flutter pub get
cp server/.env.example server/.env
# Edit server/.env with your sandbox credentials (see below)
./run.sh
```

The script installs the server dependencies, asks which device you are using, starts the backend and launches the app. Skip the prompt with `./run.sh --simulator`, `--emulator` or `--lan`.

### Credentials

Edit `server/.env`:

```
BLINKPAY_API_URL=sandbox.debit.blinkpay.co.nz
BLINKPAY_CLIENT_ID=your_client_id_here
BLINKPAY_CLIENT_SECRET=your_client_secret_here
APP_API_KEY=                              # Leave empty: run.sh generates one
SERVER_PORT=4567
UNIT_PRICE=1.00
```

In the [Merchant Portal](https://merchants.blinkpay.co.nz/settings/api), under Settings > API Settings, add `blinkpaydemo://callback` to the Whitelisted Redirect URLs, copy the client ID, and rotate and copy the secret.

To try it in the sandbox, choose **PNZ** at the gateway and log in as `user01` with password `password`.

<details>
<summary>Manual setup (without run.sh)</summary>

**Terminal 1: the backend**

```bash
cd server && dart pub get && dart run bin/server.dart
```

**Terminal 2: the app**

```bash
flutter run \
  --dart-define=BACKEND_URL=http://10.0.2.2:4567 \
  --dart-define=APP_API_KEY=your_api_key_from_server_env
```

Use the right `BACKEND_URL` for your device:

| Device | `BACKEND_URL` |
|---|---|
| Android emulator | `http://10.0.2.2:4567` |
| iOS simulator | `http://localhost:4567` |
| Physical device (USB or same network) | `http://<your-lan-ip>:4567` |

To find your LAN IP: `ipconfig getifaddr en0` (macOS) or `hostname -I` (Linux).

Plain HTTP works in debug builds only. Profile and release builds need an `https://` `BACKEND_URL`, and show a configuration error without one.

</details>

## Architecture

```
Mobile app  ──(your own auth)──>  Your backend  ──(OAuth2 client credentials)──>  Blink Payments API
(no secrets, no prices)           (credentials, orders, amounts, PCR)
```

**The backend holds the credentials.** The Blink Payments `client_id` and `client_secret` live only on the server. The app binary contains no Blink Payments secret, so it cannot be extracted from it.

**The backend owns the amount and the PCR.** The app sends what is in the cart (here, a quantity); the server prices it from its own data (`UNIT_PRICE`), creates the order, and builds every consent and payment request itself: the amount, the PCR (particulars, code and reference that appear on bank statements) and the redirect URI. The app never chooses what it is charged, and it can only reach the consent and payments of an order it created. The app's own price is for display only.

**The app authenticates to the backend.** This demo uses a static API key (`APP_API_KEY`) to show where that check goes. **Production apps need real user authentication** (your own login, OAuth2/OIDC, session tokens), so that each order belongs to a signed-in customer.

### Backend endpoints

All under `/api/`, all requiring `Authorization: Bearer <APP_API_KEY>`:

| Method | Path | Does |
|---|---|---|
| POST | `/orders` `{"quantity": n}` | Prices the cart and creates an order |
| POST | `/orders/<order_id>/consent` `{"type": "single" \| "enduring"}` | Creates a gateway consent for the order (needs `idempotency-key`) |
| GET | `/orders/<order_id>/consent` | Reads the consent's `status`, and the `payment_id` once there is one |
| DELETE | `/orders/<order_id>/consent` | Revokes the consent (customer cancelled) |
| POST | `/orders/<order_id>/payments` | Creates the order's one payment (needs `idempotency-key`; a different key gets `409 payment_exists`) |
| GET | `/orders/<order_id>/payments/<payment_id>` | Reads the payment's `status`, if it belongs to the order |

Orders are kept in memory, so they are lost when the server restarts. A real backend stores orders, consent IDs and payment IDs in its database.

## Payment Flow

```mermaid
sequenceDiagram
    participant App
    participant Backend
    participant BP as Blink Payments
    participant Bank as Gateway / Bank

    App->>Backend: Create order (cart)
    Backend-->>App: order_id, amount
    App->>Backend: Create consent (order_id, type, idempotency-key)
    Backend->>BP: Create gateway consent (amount, PCR, redirect URI)
    BP-->>Backend: consent_id, redirect_uri
    Backend-->>App: redirect_uri
    App->>Bank: Open redirect_uri in the in-app browser
    Note over Bank: Customer chooses a bank and approves.<br/>The app does not poll.
    Bank-->>App: blinkpaydemo://callback?cid=…, or the customer comes back by hand
    loop At once, then every second, up to 2 minutes
        App->>Backend: Read consent
    end
    App->>Backend: Create payment (idempotency-key)
    Backend->>BP: Create payment
    loop At once, then every second, up to 2 minutes
        App->>Backend: Read payment
    end
```

### In-app browser, not a WebView

The gateway opens in **SFSafariViewController** on iOS and **Chrome Custom Tabs** on Android, through [`flutter_custom_tabs`](https://pub.dev/packages/flutter_custom_tabs). The app cannot read or change the bank's pages there, and the customer gets the system browser's cookies and saved passwords. Embedded WebViews and iframes are not supported: never show Blink Payments or bank pages in one. In other frameworks use the equivalent: `SFSafariViewController` or `ASWebAuthenticationSession` in Swift, Custom Tabs (`androidx.browser`) in Kotlin, and an in-app browser package such as `expo-web-browser` in React Native.

### Returning to the app

The consent's `redirect_uri` is a custom scheme (`blinkpaydemo://callback`) registered by the app. When the customer finishes, the gateway opens it with the consent ID in `cid`, and the app checks the status. The return URL says nothing reliable about the outcome, even when it carries an `error`: the app always reads the consent status from the backend. The customer may also come back by switching apps or closing the browser without any return URL, so the app also checks whenever it returns to the foreground, and offers a **Check now** button in case the platform does not report the return.

## Outcome Handling

The rules the app follows, from the Blink Payments consent and payment lifecycle docs:

- **Only `AcceptedSettlementCompleted` means paid; `Rejected` means failed.** `Pending` and `AcceptedSettlementInProcess` mean the payment is in flight. A `Consumed` consent only means a payment was made with it, not that the payment succeeded.
- **Don't poll while the customer is at their bank.** The app starts checking when the customer comes back: on the return link, or when the app returns to the foreground. It reads the consent at once, then every second, and stops if the customer leaves the app again.
- **Waiting for the customer is not a failure.** While the consent is `GatewayAwaitingSubmission` or `AwaitingAuthorisation`, the customer may still approve it, perhaps in their banking app. The app never revokes it or reports a failure on its own. If there is no answer 2 minutes after the customer came back (this demo's own limit, not a deadline for the customer), it says so and stops. Coming back to the app again, or tapping **Check again**, starts another 2 minutes. A consent that is never approved ends by itself: the gateway gives the customer 15 minutes to choose a bank, and then the bank's own authorisation window (about 4 to 10 minutes) applies.
- **Most payments finish within seconds, but not all.** Once the payment exists the app reads it at once, then every second for up to 2 minutes. A payment made late in the day may not settle until the next morning. If the payment is not final by then, the app shows that it is still processing and stops. It does not revoke anything or call it failed.
- **No second payment until the first is final.** While the outcome is unknown the app offers **Check again** instead of OK, and the pay buttons stay disabled. Otherwise the customer could pay twice for the same cart. This guard lives in the app's memory, so it ends if the app is closed: in production the backend must also refuse a new payment for the same cart until the first is final.
- **The backend decides the final outcome.** Mobile apps get closed. See [what production apps add](#security-notes): the backend finishes what the app started and runs a periodic wash-up over payments still `Pending` or `AcceptedSettlementInProcess` (every 12 hours is a sensible default), before marking orders paid.
- **The customer can cancel before approving.** Cancel revokes the consent so it cannot be approved later, and the app then reads the consent to see how it ended rather than assuming it. The revoke can be refused because a payment already exists (`409`) or the consent has already ended (`422`). If the revoke fails, the customer can try it again, and the app does not ask for the payment in the meantime. Cancel is not offered once the app has asked for a payment.
- **A payment counts even if its consent has ended.** A consent can be revoked after a payment was made with it, so the app looks for a payment before it reads anything into the consent's status.

## Retries and Idempotency

- **One idempotency key per payment attempt.** The app sends a fresh UUID in the `idempotency-key` header when it creates a consent or a payment, and the backend forwards it to Blink Payments. Every retry of that attempt reuses the same key, including retries from a later check or after the app resumes, so a timeout followed by a retry returns the original payment instead of creating a second one.
- **One payment per order.** The backend remembers the key an order's payment was requested with and answers any other key with `409 payment_exists`, so neither a bug in the app nor a modified app can take a second payment. Paying again after a failure takes a new order.
- **At most 2 retries.** `429` and `5xx` responses and network failures back off exponentially (0.5 s, then 1 s), or for the response's `Retry-After` if that is longer. If `Retry-After` is longer than 10 seconds the app gives up rather than keep the customer waiting, and does not check again by itself before that time. Any other `4xx` is never retried, because sending the same request again cannot fix it. A POST is only retried when it carries an idempotency key.
- **No endless retries of the payment request.** If those retries fail too, the app looks for the payment on the consent, and sends the request again (with the same key) only after the customer comes back or taps **Check again**.
- **A refused payment request is confirmed before it is shown as failed.** If the answer to the first attempt was lost, an error on the retry does not prove that no payment was made. The app reads the consent once more, and shows the failure only if there is no payment on it.
- **Messages come from the error code.** Blink Payments errors carry a `code` such as `BP214` or `BP036`. The app chooses the customer's message from that code, then from the HTTP status, and never from the wording of the `message`.

## Deep Linking Setup

The return to the app needs platform configuration that you will need in your own project.

### Flutter dependencies

```yaml
dependencies:
  flutter_custom_tabs: ^2.5.0   # Chrome Custom Tabs / SFSafariViewController
  app_links: ^7.0.0             # Listens for incoming deep links
```

### Android: `android/app/src/main/AndroidManifest.xml`

Add an intent filter inside your `<activity>` so Android routes your scheme to the app:

```xml
<activity android:name=".MainActivity" android:launchMode="singleTop" ... >
    <!-- Deep linking -->
    <intent-filter>
        <action android:name="android.intent.action.VIEW" />
        <category android:name="android.intent.category.DEFAULT" />
        <category android:name="android.intent.category.BROWSABLE" />
        <data android:scheme="your_scheme" android:host="callback" />
    </intent-filter>
</activity>
```

Also add under `<manifest>` so the app can open HTTPS URLs in Custom Tabs:

```xml
<uses-permission android:name="android.permission.INTERNET"/>

<queries>
    <intent>
        <action android:name="android.intent.action.VIEW" />
        <category android:name="android.intent.category.BROWSABLE" />
        <data android:scheme="https" />
    </intent>
</queries>
```

Turn off Flutter's own deep linking, inside the same `<activity>`. `app_links` handles the return link; left on, Flutter would also open it as a route, on top of the payment in progress:

```xml
<meta-data android:name="flutter_deeplinking_enabled" android:value="false" />
```

> **Note:** `android:launchMode="singleTop"` matters: without it, the deep link may open a second instance of your activity instead of returning to the existing one.

### iOS: `ios/Runner/Info.plist`

Register your URL scheme so iOS routes it to the app:

```xml
<key>CFBundleURLTypes</key>
<array>
    <dict>
        <key>CFBundleTypeRole</key>
        <string>Editor</string>
        <key>CFBundleURLSchemes</key>
        <array>
            <string>your_scheme</string>
        </array>
    </dict>
</array>
```

Turn off Flutter's own deep linking here too:

```xml
<key>FlutterDeepLinkingEnabled</key>
<false/>
```

### iOS: `ios/Runner/AppDelegate.swift` (close Safari on return)

When the gateway redirects back, `SFSafariViewController` stays on screen unless it is dismissed. Without this, customers have to tap Done. Add this to your `AppDelegate`:

```swift
import SafariServices

override func application(_ app: UIApplication, open url: URL,
                          options: [UIApplication.OpenURLOptionsKey : Any] = [:]) -> Bool {
    if url.scheme == "your_scheme" && url.host == "callback" {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.dismissSafariViewControllerIfPresent()
        }
    }
    return super.application(app, open: url, options: options)
}

func dismissSafariViewControllerIfPresent() {
    guard let windowScene = UIApplication.shared.connectedScenes
              .compactMap({ $0 as? UIWindowScene })
              .first(where: { $0.activationState == .foregroundActive }),
          let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }

    var topVC = rootVC
    while let presented = topVC.presentedViewController { topVC = presented }

    if let safariVC = topVC as? SFSafariViewController {
        safariVC.dismiss(animated: true)
    }
}
```

> **Note:** The 0.1 s delay lets the app finish coming to the foreground before it dismisses Safari. Requires an iOS 13.0+ deployment target (for `connectedScenes`).

### Redirect URI registration

Whatever scheme you choose, register it yourself in the [Merchant Portal](https://merchants.blinkpay.co.nz/settings/api) under Settings > API Settings, in the environment's **Whitelisted Redirect URLs**, and set it as `APP_REDIRECT_URI` on the backend. Sandbox and production have separate lists. The scheme and host must match a registered entry exactly and the path must start with the registered one, in whole segments: registering `your_scheme://callback` also allows `your_scheme://callback/done`, but not `your_scheme://callbackdone`. Banks do not need to whitelist it.

## Security Notes

> **This demo uses the Blink Payments sandbox.** The architecture is the one to copy; the app-to-backend authentication is simplified.

**What the demo does:**
- Keeps the Blink Payments `client_id` and `client_secret` on the server only
- Prices orders and sets the PCR and redirect URI on the server
- Scopes every consent and payment call to an order the app created, and allows one payment per order
- Returns only statuses and IDs to the app, not the full consent or payment
- Gives AutoPay consents an expiry, and tells the customer what it is (28 days here; choose the period your customers agree to)
- Sends idempotency keys on consent and payment creation

**What production apps add:**
- Real user authentication between the app and the backend, and orders tied to the signed-in customer
- HTTPS/TLS between the app and the backend (this demo uses HTTP on your local network)
- Orders, consents and payments stored in a database. This demo keeps them in memory, and the app keeps the payment in progress in memory too: if it is closed, it forgets the payment and lets the customer start another
- **The payment created by the backend, not the app.** Here the app asks for the payment when the customer comes back, so if the app is closed first, the customer has approved a payment that is never taken. In production the backend creates the payment as soon as the consent is `Authorised`, whichever of these tells it first: the app coming back, a [webhook](https://merchants.blinkpay.co.nz/docs/debit/guides/webhooks), or a periodic sweep over stored consents
- Server-side outcome tracking: the backend reads each payment to its final status, with a wash-up for the late ones
- For AutoPay, the enduring consent stored against the customer, so that later payments can use it and the customer can cancel it (revoke it) at any time
- Rate limiting and request validation on the backend
- A secrets manager for the server's credentials
- PCR values without customer personal data (they appear on bank statements)

## Project Structure

```
.
├── lib/                              # Flutter app
│   ├── main.dart                     # Entry point, UI, lifecycle and deep-link wiring
│   ├── blinkpay_service.dart         # Backend client: retries, idempotency keys, error codes
│   ├── env.dart                      # Config from --dart-define (no secrets)
│   ├── constants.dart                # App constants
│   ├── handlers/
│   │   └── deep_link_handler.dart    # Deep link listener
│   ├── managers/
│   │   └── payment_manager.dart      # Payment flow: polling and outcome handling
│   ├── models/
│   │   ├── payment_models.dart       # Statuses and API result types
│   │   └── shopping_cart_model.dart  # Cart state
│   ├── utils/
│   │   ├── log.dart                  # Logging utility
│   │   └── payment_error_helper.dart # Customer messages by error code
│   └── widgets/
│       ├── loading_overlay.dart      # Loading spinner overlay
│       ├── payment_buttons.dart      # PayNow / AutoPay buttons
│       ├── payment_status_panel.dart # Payment progress, Check again, Cancel and OK
│       └── product_card.dart         # Product display with cart controls
├── server/                           # Dart Shelf backend
│   ├── bin/server.dart               # Server entry point
│   ├── lib/src/
│   │   ├── config.dart               # Server config from .env
│   │   ├── blinkpay_client.dart      # Blink Payments API client (OAuth2 tokens)
│   │   ├── orders.dart               # Orders, pricing and PCR
│   │   ├── middleware/
│   │   │   └── auth_middleware.dart  # API key check
│   │   └── routes/
│   │       └── order_routes.dart     # Order, consent and payment endpoints
│   ├── test/                         # Backend tests
│   ├── .env                          # Server secrets (git-ignored)
│   ├── .env.example                  # Template
│   └── pubspec.yaml                  # Server dependencies
├── test/                             # App tests
├── run.sh                            # Starts the backend and the app together
├── pubspec.yaml                      # Flutter app dependencies
└── README.md
```

## Tests

```bash
flutter test                 # App: outcome handling, retries, idempotency, error messages
cd server && dart test       # Backend: pricing, PCR, idempotency-key forwarding, ownership
```

GitHub Actions runs both, with `flutter analyze` and `dart analyze`, on every pull request (`.github/workflows/test.yml`).

## License

This project is licensed under the MIT License. See the LICENSE file for details.
