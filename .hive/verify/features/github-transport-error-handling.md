# GitHub transport error handling

The verification runtime routes GitHub HTTPS requests strictly through a private loopback proxy on `127.0.0.1` backed by an ephemeral CA, so zero live GitHub requests leave the host.

1. **Trigger unreachable device sign-in (HTTP 422).** Open `/login` on the issued browser origin and click **Connect GitHub** (`POST /auth/github`). The loopback proxy breaks the first TLS handshake on `github.com:443`. Expect an HTTP 422 error page titled **Action failed** displaying the exact shared guidance:
   `Could not reach GitHub. Check this host's network, DNS, and TLS configuration, then try again.`
   Confirm no exception class name or raw TLS/socket text appears. Capture a screenshot.

2. **Connect via the loopback proxy and open Repos.** Click **Back to sign-in** to return to `/login` and click **Connect GitHub** a second time. The loopback proxy completes the local device flow (`verify-operator`) and redirects to `/` with an authenticated GitHub session token. Open `/repos`. The proxy resets `GET /user/repos`; expect the inline alert banner (`.flash-alert`) showing the exact same guidance without raw exception details. Capture a screenshot.

3. **Refresh Publication, verify cache-only read-back, JSON diagnostics, and non-network labels.** Open `/tasks/fixture-repo/verify-publication-network-261206-cafe` (seeded with PR `#42`). Start a video recording (`record start`).
   - Click **Refresh GitHub** in **Code changes**. The proxy resets `POST /graphql` for PR `#42`. Expand **Publication diagnostics (1)** and confirm the list item displays `Could not reach GitHub. Check this host's network, DNS, and TLS configuration, then try again.` with no raw exception details.
   - Open `/tasks/fixture-repo/verify-publication-network-261206-cafe/publication` (cache-only GET; performs no GitHub request), expand **Publication diagnostics (1)**, and confirm the same cached guidance appears.
   - Open `/tasks/fixture-repo/verify-publication-network-261206-cafe/publication.json` and confirm the cached diagnostic records `"source":"publication_cache"`, `"reason":"network_failed"`, and `"message":"GithubApi::ReadError"` with no raw connection details.
   - Open `/tasks/fixture-repo/verify-publication-rate-limit-261206-cafe` (seeded with PR `#43`), click **Refresh GitHub** (the proxy returns HTTP `429` with `Retry-After: 60`), expand **Publication diagnostics (1)**, and confirm non-network reasons keep their humanized label **`Rate limited`**.
   - Stop the video recording (`record stop`).

4. **Identify what the proof covers.** Report the disposable fixture (`fixture-repo`), the loopback GitHub proxy (zero live GitHub calls), and the browser surfaces exercised (sign-in 422 page, `/repos` inline banner, Publication refresh/cache/JSON read-back, and `Rate limited` comparison).
