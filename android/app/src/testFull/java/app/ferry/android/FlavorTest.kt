package app.ferry.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/** The sideload (GitHub / website) build keeps the original behaviour and applicationId. */
class FlavorTest {
    @Test fun notPlayBuild() = assertFalse(BuildConfig.PLAY_BUILD)
    @Test fun sameApplicationId() = assertEquals("app.ferry.android", BuildConfig.APPLICATION_ID)
}
