using System.Reflection;
using Dgm;
using UnityEngine;

namespace DgmCustomCourses;

// EA 1.8 added an optional EnvironmentProfile parameter. Resolve the wrapper
// at runtime so the plugin does not bind to either version's exact signature.
internal static class CoursePreviewImages
{
    private static readonly MethodInfo PreviewMethod = typeof(CourseLayout)
        .GetMethods(BindingFlags.Public | BindingFlags.Instance)
        .Where(method => method.Name == "GetCoursePreviewImage" && method.ReturnType == typeof(Sprite))
        .Where(method => method.GetParameters().All(parameter => parameter.IsOptional))
        .OrderBy(method => method.GetParameters().Length)
        .FirstOrDefault();
    private static bool _warningLogged;

    public static Sprite GetCoursePreview(CourseLayout layout)
    {
        if (layout == null) return null;
        try
        {
            if (PreviewMethod == null) throw new MissingMethodException("No supported CourseLayout.GetCoursePreviewImage overload was found.");
            var arguments = PreviewMethod.GetParameters().Select(parameter => parameter.DefaultValue).ToArray();
            return PreviewMethod.Invoke(layout, arguments) as Sprite;
        }
        catch (Exception ex)
        {
            if (!_warningLogged)
            {
                _warningLogged = true;
                Plugin.LogSource.LogWarning($"Could not read the game's course preview; course registration will continue: {(ex.InnerException ?? ex).Message}");
            }
            return null;
        }
    }
}
