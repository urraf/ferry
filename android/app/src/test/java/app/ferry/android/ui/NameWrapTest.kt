package app.ferry.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class NameWrapTest {
    @Test fun breakOpportunitiesAfterSeparators() {
        val z = "​"
        assertEquals("farhans-${z}MacBook-${z}Air", wrappableName("farhans-MacBook-Air"))
        assertEquals("DESKTOP-${z}7F3K2_${z}lab.${z}local", wrappableName("DESKTOP-7F3K2_lab.local"))
        assertEquals("Pixel 9 Pro", wrappableName("Pixel 9 Pro"))
        assertEquals("trailing-", wrappableName("trailing-")) // nothing after the last char
        assertEquals("", wrappableName(""))
    }
}
