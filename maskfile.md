# Zengine

## run

```sh
zig build run
```

## demo (demo)

```sh
zig build ${demo}-run
```

## test

```sh
zig build test --summary all
```

## watch

```sh
watchexec -c -r -e zig -- zig build sandbox-run
```

## build

```sh
zig build
```

## release

```sh
zig build --release=small
```

## hotmod-run

```sh
zig build hotmod-run
```

## hotmod-module

```sh
zig build hotmod-module
```
