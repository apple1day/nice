package com.anxiong.nicevideos;

import android.content.Context;
import android.content.pm.PackageInfo;
import android.os.Bundle;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.Test;
import org.junit.runner.RunWith;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertTrue;
import static org.junit.Assume.assumeNotNull;

/** Invoked in two separate app processes around a real adb install -r of the published APK. */
@RunWith(AndroidJUnit4.class)
public final class UpgradeStateTest {
    private static final String PREFERENCES = "apk_upgrade_acceptance";
    private static final String FILE = "apk-upgrade-sentinel.txt";

    @Test public void seedState() throws Exception {
        Bundle arguments = InstrumentationRegistry.getArguments();
        String token = arguments.getString("upgradeToken");
        assumeNotNull(token); // The regular playback suite does not orchestrate an APK replacement.
        Context app = InstrumentationRegistry.getInstrumentation().getTargetContext();
        assertTrue(app.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                .edit().putString("token", token).commit());
        Files.write(new File(app.getFilesDir(), FILE).toPath(), token.getBytes(StandardCharsets.UTF_8));
    }

    @Test public void verifyStateAfterUpgrade() throws Exception {
        Bundle arguments = InstrumentationRegistry.getArguments();
        String token = arguments.getString("upgradeToken");
        assumeNotNull(token);
        Context app = InstrumentationRegistry.getInstrumentation().getTargetContext();
        PackageInfo info = app.getPackageManager().getPackageInfo(app.getPackageName(), 0);
        assertEquals(arguments.getString("expectedVersionName"), info.versionName);
        assertEquals(Integer.parseInt(arguments.getString("expectedVersionCode")), info.versionCode);
        assertEquals(token, app.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getString("token", null));
        assertEquals(token, new String(Files.readAllBytes(new File(app.getFilesDir(), FILE).toPath()), StandardCharsets.UTF_8));
        assertTrue(app.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().clear().commit());
        assertTrue(new File(app.getFilesDir(), FILE).delete());
    }
}
