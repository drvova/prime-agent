//! The kernel on Steel: a confined engine (`super::super::confinement`)
//! with the kernel's primitives bound as Steel functions.

use std::sync::Arc;

use steel::rerrs::{ErrorKind, SteelErr};
use steel::rvals::SteelVal;
use steel::steel_vm::engine::Engine;

use super::{
    Arguments, Arity, Interrupter, KernelEngine, OutputSink, PrimitiveCall, Reply, Shape, Stream,
};

/// Run before each cell in the session's engine and in the one its macro
/// bodies run in: the cell's own ports, whatever the last cell left there.
const CELL_PORTS: &str = "(current-output-port %cell-output) (current-error-port %cell-errors) \
                          (current-input-port (open-input-string \"\"))";

/// A session's Steel engine.
pub(in crate::kernel::scheme) struct SteelKernel {
    pub(in crate::kernel::scheme) engine: Engine,
}

/// One of the session's two ports: what Scheme prints goes to `sink`.
struct CellOutput {
    sink: OutputSink,
    stream: Stream,
}

impl std::io::Write for CellOutput {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        (self.sink)(self.stream, bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl KernelEngine for SteelKernel {
    fn define_primitive(&mut self, name: &str, arity: Arity, call: PrimitiveCall) {
        let named = name.to_string();
        self.engine.register_value(
            name,
            SteelVal::anonymous_boxed_function(Arc::new(move |given: &[SteelVal]| {
                if !arity.admits(given.len()) {
                    return Err(SteelErr::new(
                        ErrorKind::ArityMismatch,
                        format!("{named} takes {arity}, got {}", given.len()),
                    ));
                }
                let arguments = Arguments(
                    given
                        .iter()
                        .cloned()
                        .map(|value| {
                            super::super::limits::plain_data(value)
                                .map_err(|error| error.to_string())
                        })
                        .collect(),
                );
                match call(&arguments) {
                    Ok(Reply::Text(text)) => Ok(SteelVal::StringV(text.into())),
                    Ok(Reply::Data(value, Shape::Tool)) => {
                        Ok(super::super::native::scheme_value(value))
                    }
                    Ok(Reply::Data(value, Shape::Rizin)) => {
                        Ok(super::super::rizin::scheme_value(value))
                    }
                    Ok(Reply::Void) => Ok(SteelVal::Void),
                    Err(reason) => Err(SteelErr::new(ErrorKind::Generic, reason)),
                }
            })),
        );
    }

    fn define_text(&mut self, name: &str, value: Option<&str>) {
        self.engine.register_value(
            name,
            value.map_or(SteelVal::BoolV(false), |text| {
                SteelVal::StringV(text.into())
            }),
        );
    }

    fn define_contracts(
        &mut self,
        refusals: super::super::contracts::Refusals,
    ) -> Result<(), String> {
        super::super::contracts::register_steel(&mut self.engine, refusals)
    }

    fn define_output(&mut self, sink: OutputSink) {
        for (name, stream) in [
            ("%cell-output", Stream::Output),
            ("%cell-errors", Stream::Errors),
        ] {
            let port = || {
                SteelVal::new_dyn_writer_port(CellOutput {
                    sink: Arc::clone(&sink),
                    stream,
                })
            };
            self.engine.register_value(name, port());
            // What a macro body prints is its cell's output too.
            self.engine.with_macro_engine(|macros| {
                macros.register_value(name, port());
            });
        }
    }

    fn load(&mut self, source: &str) -> Result<(), String> {
        super::super::contracts::load_steel(&mut self.engine, source)
            .map_err(|error| error.to_string())
    }

    fn load_skill(&mut self, source: &str) -> Result<(), String> {
        self.load(source)
    }

    fn discard_output(&mut self) -> Result<(), String> {
        self.engine
            .run("(current-output-port (open-output-string))")
            .map(|_| ())
            .map_err(|error| error.to_string())
    }

    fn interrupter(&mut self) -> Interrupter {
        Interrupter::Steel(super::super::confinement::controllers(&mut self.engine))
    }

    fn run_cell(&mut self, code: &str) -> Result<Option<String>, String> {
        let engine = &mut self.engine;
        engine
            .with_macro_engine(|macros| macros.run(CELL_PORTS))
            .transpose()
            .and_then(|_| engine.run(CELL_PORTS))
            .and_then(|_| engine.run(code.to_string()))
            .map(|values| {
                values
                    .into_iter()
                    .rev()
                    .find(|value| !matches!(value, SteelVal::Void))
                    .map(|value| value.to_string())
            })
            .map_err(|error| error.to_string())
    }
}
