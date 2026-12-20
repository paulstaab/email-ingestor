# Project toolchain: 1.100.1
# Floating tags deliberately pull the newest base-image security updates on every build.
FROM rust:slim-trixie AS build
WORKDIR /build
COPY Cargo.toml Cargo.lock rust-toolchain.toml ./
COPY src ./src
RUN cargo build --locked --release

FROM gcr.io/distroless/cc-debian13:nonroot
COPY --from=build /build/target/release/email-ingestor /usr/local/bin/email-ingestor
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/email-ingestor"]
