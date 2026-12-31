using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;

namespace NetfixApp;

/// Colors that follow Windows' light or dark app mode, and the few building blocks every screen uses.
public static class Theme
{
    public static bool Dark { get; private set; }
    public static Brush Background = Brushes.White, Card = Brushes.White, Line = Brushes.LightGray, Text = Brushes.Black,
                        Subtle = Brushes.Gray, Accent = Brushes.RoyalBlue, Secondary = Brushes.WhiteSmoke,
                        Good = Brushes.Green, Warn = Brushes.Orange, Bad = Brushes.Red, GoodSoft = Brushes.Honeydew;

    public static void Load(bool? dark = null)
    {
        Dark = dark ?? ReadDark();
        Background = B(Dark ? "#1E1F22" : "#F5F6F8");
        Card = B(Dark ? "#2A2C30" : "#FFFFFF");
        Line = B(Dark ? "#3A3D42" : "#E1E4E8");
        Text = B(Dark ? "#F2F3F5" : "#1B1D21");
        Subtle = B(Dark ? "#A7ABB2" : "#5F6670");
        Accent = B(Dark ? "#4C8DFF" : "#2563EB");
        Secondary = B(Dark ? "#34373C" : "#EEF0F3");
        Good = B(Dark ? "#4ADE80" : "#15803D");
        Warn = B(Dark ? "#FBBF24" : "#B45309");
        Bad = B(Dark ? "#F87171" : "#DC2626");
        GoodSoft = B(Dark ? "#1F3A2A" : "#ECFDF3");
    }

    static bool ReadDark()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue("AppsUseLightTheme") is int light && light == 0;
        }
        catch { return false; }
    }

    static SolidColorBrush B(string hex)
    {
        var b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
        b.Freeze();
        return b;
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    /// A dark title bar in dark mode (Windows 10 20H1 and later; ignored elsewhere).
    public static void StyleTitleBar(Window window)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        var on = Dark ? 1 : 0;
        if (hwnd != IntPtr.Zero) DwmSetWindowAttribute(hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, ref on, sizeof(int));
    }

    // MARK: - Building blocks

    public static TextBlock Txt(string text, double size = 14, bool bold = false, Brush? color = null, double bottom = 0)
    {
        return new TextBlock
        {
            Text = text,
            FontSize = size,
            FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
            Foreground = color ?? Text,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, bottom),
        };
    }

    static ControlTemplate? buttonTemplate;

    /// A rounded button: no Windows 7 gradients, a hover and a disabled look.
    static ControlTemplate ButtonTemplate()
    {
        if (buttonTemplate != null) return buttonTemplate;
        var t = new ControlTemplate(typeof(Button));
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        border.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Control.BorderBrushProperty));
        border.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Control.BorderThicknessProperty));
        var content = new FrameworkElementFactory(typeof(ContentPresenter));
        content.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        content.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        content.SetValue(FrameworkElement.MarginProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.AppendChild(content);
        t.VisualTree = border;
        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(UIElement.OpacityProperty, 0.85));
        var disabled = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabled.Setters.Add(new Setter(UIElement.OpacityProperty, 0.5));
        t.Triggers.Add(hover);
        t.Triggers.Add(disabled);
        t.Seal();
        return buttonTemplate = t;
    }

    public static Button MakeButton(string label, Action onClick, bool primary = false, bool large = false, bool enabled = true)
    {
        var b = new Button
        {
            Content = label,
            FontSize = large ? 17 : 14,
            FontWeight = primary ? FontWeights.SemiBold : FontWeights.Normal,
            Padding = large ? new Thickness(36, 14, 36, 14) : new Thickness(16, 7, 16, 7),
            Foreground = primary ? Brushes.White : Text,
            Background = primary ? Accent : Secondary,
            BorderBrush = primary ? Accent : Line,
            BorderThickness = new Thickness(1),
            Cursor = Cursors.Hand,
            Template = ButtonTemplate(),
            IsEnabled = enabled,
            Margin = new Thickness(0, 0, 8, 8),
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    /// Text that acts like a link.
    public static Button MakeLink(string label, Action onClick, double size = 14)
    {
        var b = new Button
        {
            Content = label,
            FontSize = size,
            Foreground = Accent,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            Cursor = Cursors.Hand,
            Template = ButtonTemplate(),
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    public static Border CardBox(UIElement child, Brush? stripe = null, Brush? background = null)
    {
        return new Border
        {
            Background = background ?? Card,
            BorderBrush = stripe ?? Line,
            BorderThickness = stripe != null ? new Thickness(4, 1, 1, 1) : new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(18, 14, 18, 14),
            Margin = new Thickness(0, 0, 0, 12),
            Child = child,
        };
    }

    public static WrapPanel Row(params UIElement[] children)
    {
        var row = new WrapPanel { Orientation = Orientation.Horizontal };
        foreach (var c in children) row.Children.Add(c);
        return row;
    }

    /// A closed section that opens on click ("Show the steps ›"), drawn with the theme's colors.
    public static StackPanel Disclosure(string title, UIElement content, bool open = false, double top = 6)
    {
        var panel = new StackPanel { Margin = new Thickness(0, top, 0, 0) };
        var holder = new ContentControl { Content = content, Visibility = open ? Visibility.Visible : Visibility.Collapsed, Margin = new Thickness(0, 6, 0, 0) };
        Button? toggle = null;
        toggle = MakeLink((open ? "▾ " : "▸ ") + title, () =>
        {
            var show = holder.Visibility != Visibility.Visible;
            holder.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            toggle!.Content = (show ? "▾ " : "▸ ") + title;
        }, 13);
        panel.Children.Add(toggle);
        panel.Children.Add(holder);
        return panel;
    }

    public static StackPanel Steps(IEnumerable<string> steps)
    {
        var list = new StackPanel();
        var n = 1;
        foreach (var s in steps)
        {
            var row = new DockPanel { Margin = new Thickness(0, 0, 0, 4) };
            var num = Txt($"{n++}.", 14, color: Subtle);
            num.Width = 24;
            DockPanel.SetDock(num, Dock.Left);
            row.Children.Add(num);
            row.Children.Add(Txt(s));
            list.Children.Add(row);
        }
        return list;
    }

    public static Brush StatusColor(string status) => status switch
    {
        "pass" => Good,
        "warning" => Warn,
        "fail" => Bad,
        _ => Subtle,
    };
}
