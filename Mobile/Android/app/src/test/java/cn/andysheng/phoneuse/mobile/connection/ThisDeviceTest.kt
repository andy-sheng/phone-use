package cn.andysheng.phoneuse.mobile.connection

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ThisDeviceTest {
    @Test
    fun matchesTheModelAsAdbListsIt() {
        assertTrue(ThisDevice.sameModel("NX732J", "NX732J"))
        // `adb devices -l` puts underscores where Build.MODEL has spaces.
        assertTrue(ThisDevice.sameModel("Pixel_8_Pro", "Pixel 8 Pro"))
        assertTrue(ThisDevice.sameModel("sm-s9180", "SM-S9180"))
        assertFalse(ThisDevice.sameModel("Pixel_8", "Pixel 8 Pro"))
    }
}
