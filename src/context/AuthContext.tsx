import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import type { Session, User } from "@supabase/supabase-js";
import { supabase } from "@/integrations/supabase/client";
import { clearRememberMe, hardClearAuthStorage, isPersistedSessionExpired } from "@/lib/remember-me";

type AuthValue = {
  session: Session | null;
  user: User | null;
  loading: boolean;
  isAdmin: boolean;
  signOut: () => Promise<{ error: any }>;
};

const AuthContext = createContext<AuthValue | null>(null);

export function AuthProvider({ children }: { children: ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [user, setUser] = useState<User | null>(null);
  const [loading, setLoading] = useState(true);
  const [isAdmin, setIsAdmin] = useState(false);

  useEffect(() => {
    // If a persisted token has already expired, wipe storage BEFORE Supabase
    // reads it — avoids a brief signed-in flash then a spurious refresh loop.
    if (isPersistedSessionExpired()) {
      hardClearAuthStorage();
      if (typeof window !== "undefined") {
        try { sessionStorage.setItem("hvac:auth:expired", "1"); } catch { /* ignore */ }
      }
    }

    const { data: sub } = supabase.auth.onAuthStateChange((event, s) => {
      setSession(s);
      setUser(s?.user ?? null);
      setLoading(false);
      if (event === "SIGNED_OUT" && !s) {
        hardClearAuthStorage();
      }
    });
    supabase.auth.getSession().then(({ data }) => {
      setSession(data.session);
      setUser(data.session?.user ?? null);
      setLoading(false);
    });

    // ---- Cross-tab sign-out ----
    // A tab that calls signOut() below broadcasts a message; every other open
    // tab wipes its own local + session storage and hard-navigates home so no
    // stale auth state (React, TanStack Query, cart) can linger.
    let bc: BroadcastChannel | null = null;
    const handleRemoteSignOut = () => {
      hardClearAuthStorage();
      setSession(null);
      setUser(null);
      setIsAdmin(false);
      if (typeof window !== "undefined") {
        window.location.assign("/");
      }
    };
    try {
      if (typeof BroadcastChannel !== "undefined") {
        bc = new BroadcastChannel("hvac:auth");
        bc.onmessage = (ev) => {
          if (ev?.data?.type === "signout") handleRemoteSignOut();
        };
      }
    } catch { /* ignore */ }
    // Storage-event fallback for browsers/contexts where BroadcastChannel is
    // unavailable (e.g. some privacy modes).
    const onStorage = (ev: StorageEvent) => {
      if (ev.key === "hvac:auth:signout-broadcast" && ev.newValue) {
        handleRemoteSignOut();
      }
    };
    if (typeof window !== "undefined") {
      window.addEventListener("storage", onStorage);
    }

    return () => {
      sub.subscription.unsubscribe();
      bc?.close();
      if (typeof window !== "undefined") {
        window.removeEventListener("storage", onStorage);
      }
    };
  }, []);

  useEffect(() => {
    let cancelled = false;
    if (!user) { setIsAdmin(false); return; }
    (async () => {
      // Admin status is decided SERVER-SIDE ONLY via has_role(), a
      // SECURITY DEFINER function backed by the `user_roles` table. The
      // actual grant (allowlist email -> admin role) happens exclusively
      // in the `handle_new_user` trigger at signup time, and in the
      // one-time backfill migration for pre-existing users. This effect
      // used to ALSO query `admin_allowlist` client-side and INSERT into
      // `user_roles` from the browser if the user's email matched — a
      // second, redundant grant path that:
      //   1. Depended entirely on `admin_allowlist`'s SELECT policy and
      //      `user_roles`'s (lack of an) authenticated INSERT policy to
      //      stay safe — a single RLS change elsewhere could silently
      //      turn this into a client-side privilege escalation bug.
      //   2. Could never actually *revoke* access: if an admin's role row
      //      was deleted but their email stayed on the allowlist, nothing
      //      here prevented a future reinstatement path from existing.
      // Removing it means there is now exactly one place that grants the
      // admin role (server-side, on signup/backfill), and exactly one
      // place that checks it (has_role()). Removing an admin's row from
      // `user_roles` server-side is now sufficient on its own.
      const { data: hasAdmin } = await supabase.rpc("has_role", {
        _user_id: user.id,
        _role: "admin",
      });
      if (cancelled) return;
      setIsAdmin(Boolean(hasAdmin));
    })();
    return () => { cancelled = true; };
  }, [user]);

  const signOut = async () => {
    clearRememberMe();
    let result: { error: any } = { error: null };
    try {
      result = await supabase.auth.signOut();
    } catch (err) {
      result = { error: err };
    }
    // Belt-and-braces: purge both storages regardless of Supabase's response.
    hardClearAuthStorage();
    // Broadcast to every other open tab so they wipe their own storage too.
    if (typeof window !== "undefined") {
      try {
        if (typeof BroadcastChannel !== "undefined") {
          const bc = new BroadcastChannel("hvac:auth");
          bc.postMessage({ type: "signout", at: Date.now() });
          bc.close();
        }
      } catch { /* ignore */ }
      try {
        // Storage-event fallback. Write+remove so the key doesn't linger.
        localStorage.setItem("hvac:auth:signout-broadcast", String(Date.now()));
        localStorage.removeItem("hvac:auth:signout-broadcast");
      } catch { /* ignore */ }
    }
    setSession(null);
    setUser(null);
    setIsAdmin(false);
    if (typeof window !== "undefined") {
      // Full navigation guarantees every provider/cache is torn down cleanly.
      window.location.assign("/");
    }
    return result;
  };

  return (
    <AuthContext.Provider value={{ session, user, loading, isAdmin, signOut }}>
      {children}
    </AuthContext.Provider>
  );
}

export function useAuthContext() {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuthContext must be used within AuthProvider");
  return ctx;
}
