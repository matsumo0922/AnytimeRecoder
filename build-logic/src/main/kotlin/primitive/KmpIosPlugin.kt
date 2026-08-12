package primitive

import org.gradle.api.Plugin
import org.gradle.api.Project
import org.jetbrains.kotlin.gradle.plugin.mpp.apple.XCFramework

/**
 * iOS 向け Kotlin Multiplatform ターゲットを設定する Gradle プラグイン。
 */
class KmpIosPlugin : Plugin<Project> {
    override fun apply(target: Project) {
        with(target) {
            kotlin {
                val iosTargets = listOf(
                    iosArm64(),
                    iosSimulatorArm64(),
                )

                if (path == ":shared") {
                    val xcFramework = XCFramework("shared")

                    iosTargets.forEach { iosTarget ->
                        iosTarget.binaries.framework {
                            baseName = "shared"
                            isStatic = true
                            xcFramework.add(this)
                        }
                    }
                }

                sourceSets.named { it.lowercase().startsWith("ios") }.configureEach {
                    languageSettings {
                        optIn("kotlinx.cinterop.ExperimentalForeignApi")
                    }
                }
            }
        }
    }
}
