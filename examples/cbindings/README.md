## App description
This is a very simple example that shows how to invoke liblogosdelivery functions from a C program.

## Build
1. Open terminal
2. cd to logos-delivery root folder
3. make c-logos-delivery-example -j8

This will create liblogosdelivery.so and c-logos-delivery-example binary within the build folder.

## Run
1. Open terminal
2. cd to logos-delivery root folder
3. export LD_LIBRARY_PATH=build
4. `./build/c-logos-delivery-example -h 0.0.0.0 -p 60001`

Options are short flags: `-h <host> -p <tcp-port> -k <key> -r <relay> -a <peers>`.
The discv5 UDP port is derived as `-p` + 1, so two local instances do not clash.
