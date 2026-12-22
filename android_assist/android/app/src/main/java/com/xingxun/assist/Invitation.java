package com.xingxun.assist;

import java.net.URI;

/** Accept an origin and an eight-digit code. Never interpret pasted text as a WebSocket URL. */
final class Invitation {
    final String origin;
    final String code;

    private Invitation(String origin, String code) {
        this.origin = origin;
        this.code = code;
    }

    static Invitation link(String text, boolean debug) {
        URI url = URI.create(text.trim());
        if (url.getRawAuthority() == null || !"/join".equals(url.getRawPath()) || url.getRawQuery() != null) {
            throw new IllegalArgumentException();
        }
        return of(url.getScheme() + "://" + url.getRawAuthority(), url.getRawFragment(), debug);
    }

    static Invitation of(String server, String code, boolean debug) {
        if (server == null || code == null) throw new IllegalArgumentException();
        String address = server.trim();
        if (!address.contains("://")) address = "https://" + address;
        URI url = URI.create(address);
        String host = url.getHost();
        boolean local = debug && "127.0.0.1".equals(host) && "http".equals(url.getScheme());
        if (host == null || (!local && !"https".equals(url.getScheme()))
                || url.getRawUserInfo() != null || url.getRawQuery() != null
                || url.getRawFragment() != null || url.getPort() > 65535 || url.getPort() == 0
                || !url.getRawPath().matches("/?") || !code.matches("[0-9]{8}")) {
            throw new IllegalArgumentException();
        }
        return new Invitation(url.getScheme() + "://" + url.getRawAuthority(), code);
    }
}
