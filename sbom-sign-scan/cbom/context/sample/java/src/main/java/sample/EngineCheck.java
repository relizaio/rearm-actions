package sample;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/** Engine check of the sbom-sign-scan crypto run: one SHA-256 call through the standard library. */
public final class EngineCheck {

    private EngineCheck() {
    }

    public static byte[] digest(String text) throws NoSuchAlgorithmException {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        return md.digest(text.getBytes(StandardCharsets.UTF_8));
    }

    public static void main(String[] args) throws NoSuchAlgorithmException {
        System.out.println(digest("engine check").length);
    }
}
