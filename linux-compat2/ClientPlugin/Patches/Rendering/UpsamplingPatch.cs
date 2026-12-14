using System.Reflection;
using ClientPlugin.Platform;
using HarmonyLib;
using Keen.VRage.Render.Data;
using Keen.VRage.Render12.Core.Systems;

namespace ClientPlugin.Patches.Rendering;

/// <summary>
/// Steers FSR upscaling onto the FSR 3.1 provider, and falls back to FXAA when
/// the native upscaler is not there.
///
/// The bundled Linux FidelityFX loader ships only FSR 3.1.5. Clearing
/// <see cref="DRSSettings.PreferFSR4"/> tells the renderer to select the shipped
/// 3.x provider when it creates the upscaler context.
///
/// If the loader is missing, FXAA makes UpsamplingJob use bilinear scaling.
/// The getter returns a copy, so the player's saved settings stay intact.
/// </summary>
[HarmonyPatch(typeof(SettingsManager), nameof(SettingsManager.DRS), MethodType.Getter)]
[HarmonyPatchCategory("Finish")]
internal static class UpsamplingPatch
{
    private const string Library = "amd_fidelityfx_loader_dx12.dll";

    // The getter runs per frame; probe the library once and reuse the answer.
    private static readonly Lazy<bool> Available = new(() =>
        LinuxNativeLibraryResolver.CanLoad(Library)
    );

    private static int _reported;

    static void Postfix(ref DRSSettings __result)
    {
        __result.PreferFSR4 = false;

        if (__result.AAMode != AAMode.FSR || Available.Value)
            return;

        __result.AAMode = AAMode.FXAA;

        // Report the substitution only the first time.
        if (Interlocked.Exchange(ref _reported, 1) == 0)
            Console.WriteLine(
                "[LinuxCompat] FSR upscaling needs libamd_fidelityfx_loader_dx12.so "
                    + "from the bundled dependencies; falling back to FXAA with bilinear upscaling."
            );
    }
}

// These getters read the stored mode directly. During FXAA fallback, leaving them
// enabled makes SceneDrawSystem request FSR masks that UpsamplingJob never created.
[HarmonyPatch]
[HarmonyPatchCategory("Finish")]
internal static class TemporalUpscalingPatch
{
    static IEnumerable<MethodBase> TargetMethods() =>
        [
            AccessTools.PropertyGetter(
                typeof(SettingsManager),
                nameof(SettingsManager.IsFSREnabledAndAllowed)
            ),
            AccessTools.PropertyGetter(
                typeof(SettingsManager),
                nameof(SettingsManager.IsTemporalUpscalingEnabledAndAllowed)
            ),
        ];

    static void Postfix(SettingsManager __instance, ref bool __result)
    {
        if (__result && __instance.DRS.AAMode == AAMode.FXAA)
            __result = false;
    }
}
