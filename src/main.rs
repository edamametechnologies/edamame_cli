// No unsafe code in this crate: keep it that way.
#![forbid(unsafe_code)]

use crate::CORE_VERSION;
use clap::{arg, ArgAction, Command};
use clap_complete::{generate, Generator, Shell};
use edamame_core::api::api_core::*;
use edamame_core::api::api_rpc::*;
use envcrypt::envc;
use lazy_static::lazy_static;
use std::io::{self, BufRead, ErrorKind, Write};
use std::process::exit;

const ERROR_CODE_SERVER_ERROR: i32 = 2;
const ERROR_CODE_PARAM: i32 = 3;

lazy_static! {
    pub static ref EDAMAME_TARGET: String =
        envc!("EDAMAME_CORE_TARGET").trim_matches('"').to_string();
    pub static ref EDAMAME_CA_PEM: String = envc!("EDAMAME_CA_PEM").trim_matches('"').to_string();
    pub static ref EDAMAME_CLIENT_PEM: String =
        envc!("EDAMAME_CLIENT_PEM").trim_matches('"').to_string();
    pub static ref EDAMAME_CLIENT_KEY: String =
        envc!("EDAMAME_CLIENT_KEY").trim_matches('"').to_string();
}

/// Write to stdout with retry on WouldBlock/EAGAIN and graceful handling of
/// BrokenPipe. Regular `println!` panics when stdout is non-blocking and the
/// pipe buffer is full (common when the CLI is piped through shell processing
/// that doesn't drain fast enough). This function retries transient errors
/// and silently succeeds on pipe closure.
fn write_stdout(data: &str) -> io::Result<()> {
    let stdout = io::stdout();
    let mut handle = stdout.lock();
    let mut buf = data.as_bytes();
    while !buf.is_empty() {
        match handle.write(buf) {
            Ok(n) => buf = &buf[n..],
            Err(e) if e.kind() == ErrorKind::WouldBlock => {
                std::thread::sleep(std::time::Duration::from_millis(1));
                continue;
            }
            Err(e) if e.kind() == ErrorKind::BrokenPipe => return Ok(()),
            Err(e) => return Err(e),
        }
    }
    match handle.write_all(b"\n") {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::BrokenPipe => return Ok(()),
        Err(e) if e.kind() == ErrorKind::WouldBlock => loop {
            std::thread::sleep(std::time::Duration::from_millis(1));
            match handle.write_all(b"\n") {
                Ok(()) => break,
                Err(e) if e.kind() == ErrorKind::WouldBlock => continue,
                Err(e) if e.kind() == ErrorKind::BrokenPipe => return Ok(()),
                Err(e) => return Err(e),
            }
        },
        Err(e) => return Err(e),
    }
    match handle.flush() {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::BrokenPipe => Ok(()),
        Err(e) if e.kind() == ErrorKind::WouldBlock => {
            std::thread::sleep(std::time::Duration::from_millis(1));
            match handle.flush() {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == ErrorKind::BrokenPipe => Ok(()),
                Err(_) => Ok(()),
            }
        }
        Err(e) => Err(e),
    }
}

fn print_completions<G: Generator>(gen: G, cmd: &mut Command) {
    generate(gen, cmd, cmd.get_name().to_string(), &mut io::stdout());
}

/// What this program sends about itself, and how to turn it off. The core reads
/// the variable (`core_report_opt_outs`); it makes no crash report for this
/// program.
const REPORTS_HELP: &str = "edamame_cli sends EDAMAME usage statistics and no crash reports.\nEDAMAME_USAGE_STATISTICS=off in the environment turns the usage statistics off.";

pub fn build_cli() -> Command {
    // Turn it into a &'static str by leaking it
    let core_version_runtime: String = CORE_VERSION.to_string();
    let core_version_static: &'static str = Box::leak(core_version_runtime.into_boxed_str());

    Command::new("edamame_cli")
        .version(core_version_static)
        .author("EDAMAME Technologies")
        .about("CLI RPC interface to edamame_core")
        .after_help(REPORTS_HELP)
        .subcommand(
            Command::new("completion")
                .about("Generate shell completion scripts")
                .arg(
                    arg!(<SHELL> "The shell to generate completions for")
                        .value_parser(clap::value_parser!(Shell)),
                ),
        )
        .arg(
            arg!(
                -v --verbose ... "Verbosity level (-v: info, -vv: debug, -vvv: trace)"
            )
            .required(false)
            .action(ArgAction::Count)
            .global(true),
        )
        .subcommand(
            Command::new("list-methods")
                .about("List all available RPC methods")
                .long_about("List all available RPC methods\n\nUse this command to discover what methods you can call with 'get-method-info' and 'rpc'")
                .arg(
                    arg!(--pretty "Pretty print the method list")
                        .required(false)
                        .action(ArgAction::SetTrue),
                )
        )
        .subcommand(
            Command::new("get-method-info")
                .about("Get information about a specific RPC method")
                .long_about("Get information about a specific RPC method\n\nTo see available methods first:\n  edamame_cli list-methods\n\nThen get info for a specific method:\n  edamame_cli get-method-info <METHOD_NAME>")
                .arg(
                    arg!(<METHOD> "Method name (use 'list-methods' to see available methods)")
                        .required(true)
                        .value_parser(clap::value_parser!(String)),
                ),
        )
        .subcommand(
            Command::new("list-method-infos")
                .about("List information about all available RPC methods")
                .long_about("List information about all available RPC methods\n\nThis shows detailed info for every method, including required parameters")
        )
        .subcommand(Command::new("interactive").about("Enter interactive mode"))
        .subcommand(
            Command::new("rpc")
                .about("Call a specific RPC method")
                .arg(
                    arg!(<METHOD> "Method name")
                        .required(true)
                        .value_parser(clap::value_parser!(String)),
                )
                .arg(
                    arg!([JSON_ARGS_ARRAY] "JSON arguments array")
                        .required(false)
                        .value_parser(clap::value_parser!(String)),
                )
                .arg(
                    arg!(--pretty "Pretty print the JSON response")
                        .required(false)
                        .action(ArgAction::SetTrue),
                ),
        )
}

fn run() {
    let mut cmd = build_cli();
    let matches = cmd.clone().get_matches();

    // Handle completion subcommand before other commands
    if let Some(("completion", sub_matches)) = matches.subcommand() {
        let shell = sub_matches.get_one::<Shell>("SHELL").unwrap();
        print_completions(*shell, &mut cmd);
        return;
    }

    // Check for verbose flag count
    let verbose_level = matches.get_count("verbose");
    let log_level = match verbose_level {
        0 => None,
        1 => {
            eprintln!("Info logging enabled.");
            Some("info")
        }
        2 => {
            eprintln!("Debug logging enabled.");
            Some("debug")
        }
        _ => {
            eprintln!("Trace logging enabled.");
            Some("trace")
        }
    };

    if let Some(level) = log_level {
        std::env::set_var("EDAMAME_LOG_LEVEL", level);
    }

    let verbose = verbose_level > 0;

    let exit_code = match matches.subcommand() {
        Some(("list-methods", args)) => handle_list_methods(args.get_flag("pretty"), verbose),
        Some(("get-method-info", args)) => handle_get_method_info(
            args.get_one::<String>("METHOD").unwrap().to_string(),
            verbose,
        ),
        Some(("list-method-infos", _)) => handle_list_method_infos(verbose),
        Some(("rpc", args)) => handle_rpc(
            args.get_one::<String>("METHOD").unwrap().to_string(),
            match args.get_one::<String>("JSON_ARGS_ARRAY") {
                Some(json_args_array) => json_args_array.to_string(),
                None => "[]".to_string(),
            },
            args.get_flag("pretty"),
            verbose,
        ),
        Some(("interactive", _)) => {
            interactive_mode(verbose);
            0
        }
        _ => {
            initialize_core(verbose);
            eprintln!("Invalid command, use --help for more information");
            ERROR_CODE_PARAM
        }
    };

    // Properly terminate the core
    terminate(false);

    exit(exit_code);
}

fn initialize_core(console_logging: bool) {
    let device = SystemInfoAPI {
        device_id: "".to_string(),
        model: "".to_string(),
        brand: "".to_string(),
        os_name: "".to_string(),
        os_version: "".to_string(),
        ebpf_support: "".to_string(),
        ip4: "".to_string(),
        ip6: "".to_string(),
        mac: "".to_string(),
        peer_ids: vec![],
        is_online: false,
        flutter_app_version: "".to_string(),
    };

    // By changing the executable type, we can have different logging behavior
    // "cli" is a special case in the logger that logs to file
    // "cli_verbose" falls into the default case and logs to stdout
    let executable_type = if console_logging {
        "cli_verbose".to_string()
    } else {
        "cli".to_string()
    };

    initialize(
        executable_type,
        envc!("VERGEN_GIT_BRANCH").to_string(),
        "EN".to_string(),
        device,
        false,
        false,
        false,
        false,
        true,
        false,
    );
}

fn make_example_value(arg_type: &str, arg_name: &str) -> String {
    match arg_type {
        "String" => format!("\"example_{}\"", arg_name),
        "bool" => "true".to_string(),
        "i32" | "u32" | "i64" | "u64" | "usize" => "123".to_string(),
        "f32" | "f64" => "1.5".to_string(),
        t if t.starts_with("Vec<") => "[]".to_string(),
        t if t.starts_with("Option<") => "null".to_string(),
        _ => format!("\"example_{}\"", arg_name),
    }
}

fn print_method_help_with_meta(method: &str, return_type: &str, args_meta: &[(String, String)]) {
    let _ = write_stdout(&format!("Method: {}", method));
    let _ = write_stdout(&format!("Return type: {}", return_type));
    if !args_meta.is_empty() {
        let _ = write_stdout("Arguments:");
        for (name, arg_type) in args_meta {
            let _ = write_stdout(&format!("  - {}: {}", name, arg_type));
        }
    } else {
        let _ = write_stdout("Arguments: None");
    }

    let _ = write_stdout("\nUsage examples:");
    if !args_meta.is_empty() {
        let example_values: Vec<String> = args_meta
            .iter()
            .map(|(name, ty)| make_example_value(ty, name))
            .collect();
        let _ = write_stdout(&format!(
            "  edamame_cli rpc {} '[{}]'",
            method,
            example_values.join(", ")
        ));
        let _ = write_stdout(&format!(
            "  edamame_cli rpc {} '[{}]' --pretty",
            method,
            example_values.join(", ")
        ));

        let example_object_fields: Vec<String> = args_meta
            .iter()
            .map(|(name, ty)| format!("\"{}\": {}", name, make_example_value(ty, name)))
            .collect();
        let _ = write_stdout(&format!(
            "  edamame_cli rpc {} '{{{}}}'",
            method,
            example_object_fields.join(", ")
        ));
        let _ = write_stdout(&format!(
            "  edamame_cli rpc {} '{{{}}}' --pretty",
            method,
            example_object_fields.join(", ")
        ));

        let _ = write_stdout("\nParameter mapping (array form):");
        for (i, (name, arg_type)) in args_meta.iter().enumerate() {
            let _ = write_stdout(&format!("  [{}] -> {} ({})", i, name, arg_type));
        }

        let _ = write_stdout("\nNotes:");
        let _ = write_stdout(
            "  - You can pass arguments as a JSON array of values or a single JSON object.",
        );
        let _ = write_stdout(
            "  - In array form, each element must be a valid JSON literal of the expected type.",
        );
        let _ =
            write_stdout("  - In object form, use the exact argument names shown above as keys.");
    } else {
        let _ = write_stdout(&format!("  edamame_cli rpc {}", method));
        let _ = write_stdout(&format!("  edamame_cli rpc {} --pretty", method));
    }
}

/// Map positional JSON values onto the daemon's named-argument object using
/// the method's argument metadata. Pure, split out of `handle_rpc` for unit
/// tests. Returns the serialized JSON object, or a user-facing error message
/// on arity mismatch.
fn positional_args_to_object(
    method: &str,
    args_meta: &[(String, String)],
    values: Vec<serde_json::Value>,
) -> Result<String, String> {
    if values.len() != args_meta.len() {
        return Err(format!(
            ">>>> Argument count mismatch for {}: provided {}, expected {}",
            method,
            values.len(),
            args_meta.len()
        ));
    }
    let mut map = serde_json::Map::with_capacity(args_meta.len());
    for ((name, _ty), value) in args_meta.iter().zip(values.into_iter()) {
        map.insert(name.clone(), value);
    }
    serde_json::to_string(&serde_json::Value::Object(map))
        .map_err(|e| format!(">>>> Error serializing positional arguments: {:?}", e))
}

/// Format an RPC result for display. With `--pretty`, valid JSON is
/// pretty-printed; anything else falls back to the raw `Result:` line.
/// Pure, split out of `handle_rpc` for unit tests.
fn format_rpc_result(result: &str, pretty: bool) -> String {
    if pretty {
        if let Ok(json_value) = serde_json::from_str::<serde_json::Value>(result) {
            serde_json::to_string_pretty(&json_value)
                .unwrap_or_else(|_| format!("Result: {}", result))
        } else {
            format!("Result: {}", result)
        }
    } else {
        format!("Result: {}", result)
    }
}

/// Pure conversion half of `fetch_method_meta`, split out for unit tests.
fn api_info_to_meta(
    api_info: edamame_core::api::api_rpc::APIInfo,
) -> (String, Vec<(String, String)>) {
    (
        api_info.return_type,
        api_info
            .args
            .into_iter()
            .map(|a| (a.name, a.arg_type))
            .collect(),
    )
}

fn fetch_method_meta(method: &str) -> Result<(String, Vec<(String, String)>), String> {
    match rpc_get_api_info(
        method.to_string(),
        &EDAMAME_CA_PEM,
        &EDAMAME_CLIENT_PEM,
        &EDAMAME_CLIENT_KEY,
        &EDAMAME_TARGET,
    ) {
        Ok(Some(api_info)) => Ok(api_info_to_meta(api_info)),
        Ok(None) => Err(format!("No information available for method: {}", method)),
        Err(e) => Err(format!("Could not fetch method info: {:?}", e)),
    }
}

fn print_method_help_from_core(method: &str) {
    match fetch_method_meta(method) {
        Ok((return_type, args_meta)) => {
            print_method_help_with_meta(method, &return_type, &args_meta);
        }
        Err(e) => {
            eprintln!("{}", e);
        }
    }
}

fn levenshtein(a: &str, b: &str) -> usize {
    let mut costs: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.chars().enumerate() {
        let mut last_cost = i;
        let mut current_cost;
        costs[0] = i + 1;
        for (j, cb) in b.chars().enumerate() {
            current_cost = costs[j + 1];
            let mut new_cost = if ca == cb { last_cost } else { last_cost + 1 };
            new_cost = new_cost.min(costs[j + 1] + 1);
            new_cost = new_cost.min(costs[j] + 1);
            last_cost = current_cost;
            costs[j + 1] = new_cost;
        }
    }
    costs[b.len()]
}

fn best_suggestion(input: &str, candidates: &[String]) -> Option<String> {
    let mut best: Option<(usize, String)> = None;
    for cand in candidates {
        let d = levenshtein(input, cand);
        match &mut best {
            Some((bd, _)) => {
                if d < *bd {
                    *bd = d;
                    best = Some((d, cand.clone()));
                }
            }
            None => {
                best = Some((d, cand.clone()));
            }
        }
    }
    if let Some((dist, name)) = best {
        if dist <= 2 {
            Some(name)
        } else {
            None
        }
    } else {
        None
    }
}

fn handle_rpc(method: String, json_args_array: String, pretty: bool, verbose: bool) -> i32 {
    initialize_core(verbose);

    // Parse the user-supplied JSON args into the single JSON-object string
    // the daemon expects on the wire. Supports three input shapes:
    //
    //   * `[]` or omitted        -> zero-argument call (no object sent)
    //   * `{"k": v, ...}`        -> passed through verbatim
    //   * `[v1, v2, ...]`        -> positional; mapped to the named-arg
    //                               object via a `get_api_info` lookup against
    //                               the daemon (the daemon is the source of
    //                               truth for arg names).
    //
    // The wire dispatch goes through `rpc_call_remote`, which forwards
    // `(method, args)` directly to the daemon's gRPC `execute` endpoint
    // without consulting the CLI's local RPC registry. This means
    // `edamame_cli` does NOT have to be rebuilt every time a new RPC
    // method is added to `edamame_core` -- the daemon dispatches by name,
    // not by local stub.
    let args_object_json: Option<String> =
        match serde_json::from_str::<serde_json::Value>(&json_args_array) {
            Ok(serde_json::Value::Array(values)) => {
                if values.is_empty() {
                    None
                } else {
                    match fetch_method_meta(&method) {
                        Ok((_ret, args_meta)) => {
                            match positional_args_to_object(&method, &args_meta, values) {
                                Ok(obj) => Some(obj),
                                Err(msg) => {
                                    eprintln!("{}", msg);
                                    print_method_help_from_core(&method);
                                    return ERROR_CODE_PARAM;
                                }
                            }
                        }
                        Err(e) => {
                            eprintln!("{}", e);
                            eprintln!(
                                ">>>> Cannot map positional arguments without API metadata. \
                             If the daemon supports this method but did not return metadata, \
                             try the object form: edamame_cli rpc {} '{{\"arg1\": value, ...}}'",
                                method
                            );
                            return ERROR_CODE_PARAM;
                        }
                    }
                }
            }
            Ok(serde_json::Value::Object(map)) => {
                // Object form: pass through verbatim. We still consult the daemon
                // for a friendlier missing/unknown-fields diagnostic when the
                // daemon knows the method; if it doesn't (or metadata lookup
                // fails for any other reason), we forward the object as-is and
                // let the daemon return the authoritative error.
                if let Ok((_ret, args_meta)) = fetch_method_meta(&method) {
                    let expected_names: Vec<String> =
                        args_meta.iter().map(|(n, _)| n.clone()).collect();
                    let provided_names: Vec<String> = map.keys().cloned().collect();
                    let missing: Vec<String> = expected_names
                        .iter()
                        .filter(|n| !map.contains_key(*n))
                        .cloned()
                        .collect();
                    let unknown: Vec<String> = provided_names
                        .iter()
                        .filter(|n| !expected_names.contains(*n))
                        .cloned()
                        .collect();
                    if !missing.is_empty() || !unknown.is_empty() {
                        if !missing.is_empty() {
                            for m in &missing {
                                eprintln!(
                                    ">>>> Missing field '{}' in provided JSON object for method {}",
                                    m, method
                                );
                            }
                        }
                        if !unknown.is_empty() {
                            eprintln!("Unknown fields present: {}", unknown.join(", "));
                            for u in &unknown {
                                if let Some(sugg) = best_suggestion(u, &expected_names) {
                                    eprintln!(
                                        "     '{}' is not expected. Did you mean '{}' ?",
                                        u, sugg
                                    );
                                }
                            }
                        }
                        print_method_help_from_core(&method);
                        return ERROR_CODE_PARAM;
                    }
                }
                match serde_json::to_string(&serde_json::Value::Object(map)) {
                    Ok(s) => Some(s),
                    Err(e) => {
                        eprintln!(">>>> Error serializing object arguments: {:?}", e);
                        return ERROR_CODE_PARAM;
                    }
                }
            }
            Ok(_) => {
                eprintln!(">>>> Error parsing JSON arguments: expected a JSON array or object");
                print_method_help_from_core(&method);
                return ERROR_CODE_PARAM;
            }
            Err(e) => {
                eprintln!(">>>> Error parsing JSON arguments: {:?}", e);
                print_method_help_from_core(&method);
                return ERROR_CODE_PARAM;
            }
        };
    let method_name_for_help = method.clone();
    match rpc_call_remote(
        &method,
        args_object_json.as_deref(),
        &EDAMAME_CA_PEM,
        &EDAMAME_CLIENT_PEM,
        &EDAMAME_CLIENT_KEY,
        &EDAMAME_TARGET,
    ) {
        Ok(result) => {
            let output = format_rpc_result(&result, pretty);
            if let Err(e) = write_stdout(&output) {
                eprintln!(">>>> Error writing to stdout: {}", e);
                return ERROR_CODE_SERVER_ERROR;
            }
        }
        Err(e) => {
            eprintln!(">>>> Error calling RPC method: {:?}", e);
            // A refusal says what to do: the help on the method's arguments
            // would only hide it.
            if !edamame_core::core_caller_account::is_refusal(&e) {
                print_method_help_from_core(&method_name_for_help);
            }
            return ERROR_CODE_SERVER_ERROR;
        }
    }
    0
}

fn handle_list_methods(pretty: bool, verbose: bool) -> i32 {
    initialize_core(verbose);

    let mut methods = match rpc_get_api_methods(
        &EDAMAME_CA_PEM,
        &EDAMAME_CLIENT_PEM,
        &EDAMAME_CLIENT_KEY,
        &EDAMAME_TARGET,
    ) {
        Ok(methods) => methods,
        Err(e) => {
            eprintln!(">>>> Error getting API methods: {:?}", e);
            return ERROR_CODE_SERVER_ERROR;
        }
    };

    // Sort methods alphabetically
    methods.sort();

    if pretty {
        let _ = write_stdout("Available RPC methods:");
        for method in methods {
            let _ = write_stdout(&format!("  {}", method));
        }
    } else {
        let _ = write_stdout(&format!("Available RPC methods: {:?}", methods));
    }
    0
}

fn handle_get_method_info(method: String, verbose: bool) -> i32 {
    initialize_core(verbose);

    let info = match rpc_get_api_info(
        method.clone(),
        &EDAMAME_CA_PEM,
        &EDAMAME_CLIENT_PEM,
        &EDAMAME_CLIENT_KEY,
        &EDAMAME_TARGET,
    ) {
        Ok(info) => info,
        Err(e) => {
            eprintln!(">>>> Error getting API info: {:?}", e);
            return ERROR_CODE_SERVER_ERROR;
        }
    };

    match &info {
        Some(api_info) => {
            let args_meta: Vec<(String, String)> = api_info
                .args
                .iter()
                .map(|a| (a.name.clone(), a.arg_type.clone()))
                .collect();
            print_method_help_with_meta(&method, &api_info.return_type, &args_meta);
        }
        None => {
            println!("No information available for method: {}", method);
        }
    }

    0
}

fn handle_list_method_infos(verbose: bool) -> i32 {
    initialize_core(verbose);

    // Get the list of all methods
    let methods = match rpc_get_api_methods(
        &EDAMAME_CA_PEM,
        &EDAMAME_CLIENT_PEM,
        &EDAMAME_CLIENT_KEY,
        &EDAMAME_TARGET,
    ) {
        Ok(methods) => methods,
        Err(e) => {
            eprintln!(">>>> Error getting API methods: {:?}", e);
            return ERROR_CODE_SERVER_ERROR;
        }
    };

    // Iterate over the list of methods and get the info for each one
    for method in methods {
        let info = match rpc_get_api_info(
            method.clone(),
            &EDAMAME_CA_PEM,
            &EDAMAME_CLIENT_PEM,
            &EDAMAME_CLIENT_KEY,
            &EDAMAME_TARGET,
        ) {
            Ok(info) => info,
            Err(e) => {
                eprintln!(">>>> Error getting API info: {:?}", e);
                continue;
            }
        };

        let _ = write_stdout(&format!("Method: {}, Info: {:?}", method, info));
    }
    0
}

fn interactive_mode(verbose: bool) {
    initialize_core(verbose);

    println!("Entering interactive mode. Type 'exit' to leave.");
    println!("Usage: <method> [JSON args object or array]");
    println!("  e.g.  get_score");
    println!("        get_score {{\"complete_only\": false}}");
    let stdin = io::stdin();
    let mut reader = stdin.lock();
    let mut line = String::new();

    loop {
        line.clear();
        print!("> ");
        io::stdout().flush().unwrap();
        reader.read_line(&mut line).unwrap();

        let trimmed = line.trim();
        if trimmed == "exit" {
            break;
        }
        if trimmed.is_empty() {
            continue;
        }

        // Split off the method name; treat the rest of the line as the JSON
        // argument blob (object or array). Anything that is not a JSON object
        // or array is rejected; positional whitespace-split tokens are not
        // supported here because the wire format the daemon dispatcher
        // expects is a single named-arg JSON object.
        let (command, args_blob) = match trimmed.split_once(char::is_whitespace) {
            Some((cmd, rest)) => (cmd.to_string(), rest.trim().to_string()),
            None => (trimmed.to_string(), String::new()),
        };

        let args_object_json: Option<String> = if args_blob.is_empty() {
            None
        } else {
            match serde_json::from_str::<serde_json::Value>(&args_blob) {
                Ok(serde_json::Value::Object(_)) => Some(args_blob.clone()),
                Ok(serde_json::Value::Array(values)) => {
                    if values.is_empty() {
                        None
                    } else {
                        match fetch_method_meta(&command) {
                            Ok((_ret, args_meta)) => {
                                if values.len() != args_meta.len() {
                                    eprintln!(
                                        ">>>> Argument count mismatch for {}: provided {}, expected {}",
                                        command,
                                        values.len(),
                                        args_meta.len()
                                    );
                                    continue;
                                }
                                let mut map = serde_json::Map::with_capacity(args_meta.len());
                                for ((name, _ty), value) in args_meta.iter().zip(values.into_iter())
                                {
                                    map.insert(name.clone(), value);
                                }
                                match serde_json::to_string(&serde_json::Value::Object(map)) {
                                    Ok(s) => Some(s),
                                    Err(e) => {
                                        eprintln!(
                                            ">>>> Error serializing positional arguments: {:?}",
                                            e
                                        );
                                        continue;
                                    }
                                }
                            }
                            Err(e) => {
                                eprintln!("{}", e);
                                continue;
                            }
                        }
                    }
                }
                Ok(_) => {
                    eprintln!(
                        ">>>> Expected a JSON object {{...}} or array [...] after the method name"
                    );
                    continue;
                }
                Err(e) => {
                    eprintln!(">>>> Error parsing JSON arguments: {:?}", e);
                    continue;
                }
            }
        };

        match rpc_call_remote(
            &command,
            args_object_json.as_deref(),
            &EDAMAME_CA_PEM,
            &EDAMAME_CLIENT_PEM,
            &EDAMAME_CLIENT_KEY,
            &EDAMAME_TARGET,
        ) {
            Ok(result) => {
                let _ = write_stdout(&format!("Result: {}", result));
            }
            Err(e) => eprintln!(">>>> Error calling RPC method: {:?}", e),
        }
    }
}

pub fn main() {
    run();
}

#[cfg(test)]
mod tests {
    use super::*;
    use edamame_core::api::api_rpc::{APIArgs, APIInfo};
    use serde_json::json;

    // --- clap parsing: every subcommand (CI-4) ---

    /// The help says how to turn the usage statistics off, with the name the
    /// core reads.
    #[test]
    fn the_help_names_the_variable_the_core_reads() {
        let help = build_cli().render_help().to_string();
        let name = edamame_core::core_report_opt_outs::USAGE_STATISTICS_ENV;
        assert!(help.contains(&format!("{name}=off")), "{help}");
    }

    #[test]
    fn cli_parses_every_subcommand() {
        for argv in [
            vec!["edamame_cli", "completion", "bash"],
            vec!["edamame_cli", "list-methods"],
            vec!["edamame_cli", "list-methods", "--pretty"],
            vec!["edamame_cli", "get-method-info", "get_score"],
            vec!["edamame_cli", "list-method-infos"],
            vec!["edamame_cli", "interactive"],
            vec!["edamame_cli", "rpc", "get_score"],
            vec!["edamame_cli", "rpc", "get_score", "[true]"],
            vec!["edamame_cli", "rpc", "get_score", "[true]", "--pretty"],
        ] {
            build_cli()
                .try_get_matches_from(&argv)
                .unwrap_or_else(|e| panic!("{:?} should parse: {e}", argv));
        }
    }

    #[test]
    fn cli_rpc_extracts_method_args_and_pretty_flag() {
        let m = build_cli()
            .try_get_matches_from(["edamame_cli", "rpc", "get_score", "[true]", "--pretty"])
            .expect("should parse");
        let (name, sub) = m.subcommand().expect("subcommand");
        assert_eq!(name, "rpc");
        assert_eq!(sub.get_one::<String>("METHOD").unwrap(), "get_score");
        assert_eq!(sub.get_one::<String>("JSON_ARGS_ARRAY").unwrap(), "[true]");
        assert!(sub.get_flag("pretty"));
    }

    #[test]
    fn cli_completion_extracts_shell() {
        let m = build_cli()
            .try_get_matches_from(["edamame_cli", "completion", "zsh"])
            .expect("should parse");
        let (name, sub) = m.subcommand().expect("subcommand");
        assert_eq!(name, "completion");
        assert!(sub.get_one::<Shell>("SHELL").is_some());
    }

    #[test]
    fn cli_get_method_info_requires_method() {
        assert!(build_cli()
            .try_get_matches_from(["edamame_cli", "get-method-info"])
            .is_err());
    }

    #[test]
    fn cli_counts_verbose_flags_globally() {
        let m = build_cli()
            .try_get_matches_from(["edamame_cli", "-vv", "list-methods"])
            .expect("should parse");
        assert_eq!(m.get_count("verbose"), 2);
    }

    #[test]
    fn cli_rejects_unknown_subcommand_flag() {
        assert!(build_cli()
            .try_get_matches_from(["edamame_cli", "list-methods", "--bogus"])
            .is_err());
    }

    // --- fetch_method_meta conversion half ---

    #[test]
    fn api_info_to_meta_maps_args_and_return_type() {
        let info = APIInfo {
            method: "set_thing".to_string(),
            args: vec![
                APIArgs {
                    name: "name".to_string(),
                    arg_type: "String".to_string(),
                },
                APIArgs {
                    name: "enabled".to_string(),
                    arg_type: "bool".to_string(),
                },
            ],
            return_type: "()".to_string(),
        };
        let (ret, meta) = api_info_to_meta(info);
        assert_eq!(ret, "()");
        assert_eq!(
            meta,
            vec![
                ("name".to_string(), "String".to_string()),
                ("enabled".to_string(), "bool".to_string()),
            ]
        );
    }

    // --- positional argument marshalling ---

    #[test]
    fn positional_args_map_to_named_object_in_order() {
        let meta = vec![
            ("name".to_string(), "String".to_string()),
            ("enabled".to_string(), "bool".to_string()),
        ];
        let obj = positional_args_to_object("set_thing", &meta, vec![json!("x"), json!(true)])
            .expect("should map");
        let parsed: serde_json::Value = serde_json::from_str(&obj).unwrap();
        assert_eq!(parsed["name"], json!("x"));
        assert_eq!(parsed["enabled"], json!(true));
    }

    #[test]
    fn positional_args_arity_mismatch_is_an_error() {
        let meta = vec![("name".to_string(), "String".to_string())];
        let err = positional_args_to_object("set_thing", &meta, vec![json!("x"), json!(true)])
            .expect_err("arity mismatch should error");
        assert!(err.contains("Argument count mismatch"), "{err}");
        assert!(err.contains("provided 2, expected 1"), "{err}");
    }

    // --- the --pretty JSON output path ---

    #[test]
    fn format_rpc_result_pretty_prints_valid_json() {
        let out = format_rpc_result("{\"a\":1,\"b\":[2,3]}", true);
        assert!(out.contains("\n"), "pretty output is multi-line: {out}");
        assert!(out.contains("\"a\": 1"));
    }

    #[test]
    fn format_rpc_result_falls_back_on_non_json() {
        assert_eq!(format_rpc_result("plain text", true), "Result: plain text");
        assert_eq!(format_rpc_result("{\"a\":1}", false), "Result: {\"a\":1}");
    }

    // --- helper text generators ---

    #[test]
    fn make_example_value_covers_wire_types() {
        assert_eq!(make_example_value("String", "user"), "\"example_user\"");
        assert_eq!(make_example_value("bool", "flag"), "true");
        assert_eq!(make_example_value("u64", "count"), "123");
        assert_eq!(make_example_value("f64", "ratio"), "1.5");
        assert_eq!(make_example_value("Vec<String>", "items"), "[]");
        assert_eq!(make_example_value("Option<String>", "maybe"), "null");
        assert_eq!(make_example_value("CustomType", "x"), "\"example_x\"");
    }

    #[test]
    fn best_suggestion_finds_close_method_names() {
        let candidates = vec![
            "get_score".to_string(),
            "compute_score".to_string(),
            "get_health".to_string(),
        ];
        assert_eq!(
            best_suggestion("get_scor", &candidates).as_deref(),
            Some("get_score")
        );
        assert_eq!(best_suggestion("totally_unrelated", &candidates), None);
    }

    #[test]
    fn levenshtein_basic_distances() {
        assert_eq!(levenshtein("", ""), 0);
        assert_eq!(levenshtein("abc", "abc"), 0);
        assert_eq!(levenshtein("abc", "abd"), 1);
        assert_eq!(levenshtein("abc", ""), 3);
    }
}
