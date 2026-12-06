Use numeric minimum and maximum in CyDo templates

All CyDo templates can call `min(a, b, ...)` and `max(a, b, ...)` to select the smallest or largest of one or more numbers. Use the `default` filter to replace a missing value before passing it to either helper. Helper names are reserved where available. Helpers take precedence over same-named macros in function calls, pipe and block filters, `is` tests, and attribute lookups when the mapping key is missing. Use `{% call %}` to invoke a same-named macro. Plain variable lookup is unaffected. Avoid naming macros or variables after helpers.
