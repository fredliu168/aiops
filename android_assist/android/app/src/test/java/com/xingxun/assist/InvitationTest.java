package com.xingxun.assist;

import org.junit.Test;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;

public final class InvitationTest {
    @Test public void acceptsInviteAndPreservesZeros() {
        Invitation invite = Invitation.link(" https://help.example:8433/join#01234567 ", false);
        assertEquals("https://help.example:8433", invite.origin);
        assertEquals("01234567", invite.code);
        assertEquals("https://help.example", Invitation.of("help.example/", invite.code, false).origin);
    }

    @Test public void rejectsAmbiguousOrInsecureAddresses() {
        for (String host : new String[]{"", "http://help.example", "https://a@b.example",
                "https://host/other", "https://host?x", "https://host#code", "https://host:99999",
                "http://127.0.0.1:8030", "wss://host/ws"}) {
            assertThrows(host, IllegalArgumentException.class, () -> Invitation.of(host, "12345678", false));
        }
        assertThrows(IllegalArgumentException.class, () -> Invitation.of("http://10.0.2.2", "12345678", true));
        assertEquals("http://127.0.0.1:8030", Invitation.of("http://127.0.0.1:8030", "12345678", true).origin);
    }

    @Test public void acceptsOnlyEightDigitsInTheFragment() {
        assertThrows(IllegalArgumentException.class, () -> Invitation.link("https:/join#01234567", false));
        for (String suffix : new String[]{"/join", "/join?code=12345678", "/#12345678", "/join#123456789",
                "/join#1234567", "/join#1234567a", "/join#12345%2034"}) {
            assertThrows(suffix, IllegalArgumentException.class,
                    () -> Invitation.link("https://help.example" + suffix, false));
        }
    }
}
