#:property PackAsTool=true
#:property ToolCommandName=exit-code-probe
#:property PackageId=Codebelt.InstallDotnet.ExitCodeProbe
#:property Version=1.0.0
#:property TargetFramework=net10.0

// A packaged .NET tool used to prove that dnx executes real tools and propagates their exit codes.
var exitCode = args.Length > 0 ? int.Parse(args[0], System.Globalization.CultureInfo.InvariantCulture) : 0;
Console.WriteLine($"exit-code-probe: exiting with {exitCode}");
return exitCode;
