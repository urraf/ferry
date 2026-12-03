package app.ferry.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Play build must be flagged, and keep the same applicationId as the sideload build. */
class FlavorTest {
    @Test fun playBuildFlag() = assertTrue(BuildConfig.PLAY_BUILD)
    @Test fun sameApplicationId() = assertEquals("app.ferry.android", BuildConfig.APPLICATION_ID)
}
