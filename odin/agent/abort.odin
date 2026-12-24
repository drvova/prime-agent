package agent

import "pa:abort"


Aborted :: struct {}

Failure :: struct {
	message: string,
}

Continue_Refusal :: enum {
	Busy,
	Nothing_To_Continue,
}

Continue_Error :: struct {
	code:    Continue_Refusal,
	message: string,
}

Error :: union {
	Aborted,
	Failure,
	Continue_Error,
}

error_text :: proc(error: Error) -> string {
	switch e in error {
	case nil:
		return ""
	case Aborted:
		return "Request was aborted"
	case Failure:
		return e.message
	case Continue_Error:
		return e.message
	}
	return ""
}

@(private)
refuse_if_aborted :: proc(signal: ^abort.Signal) -> Error {
	return abort.is_raised(signal) ? Aborted{} : nil
}

// What an operation that failed with `err` failed of: once `signal` aborted, of
// that, whatever it says. An answer it still gave stands.
@(private)
settle :: proc {
	settle_error,
	settle_answer,
}

@(private = "file")
settle_error :: proc(signal: ^abort.Signal, err: Error) -> Error {
	return err != nil && abort.is_raised(signal) ? Aborted{} : err
}

@(private = "file")
settle_answer :: proc(signal: ^abort.Signal, answer: $T, err: Error) -> (T, Error) {
	return answer, settle_error(signal, err)
}
