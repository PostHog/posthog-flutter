FROM ghcr.io/cirruslabs/flutter:3.44.0

# cirruslabs stopped publishing images at 3.44.0, and the example app needs Flutter 3.47 or later.
# Check out a newer stable release in the image's Flutter SDK.
RUN git -C "$FLUTTER_ROOT" fetch --depth 1 origin tag 3.50.1 \
    && git -C "$FLUTTER_ROOT" checkout -q 3.50.1 \
    && flutter --version

WORKDIR /app

COPY . /app

RUN flutter config --no-analytics \
    && flutter pub get

WORKDIR /app/sdk_compliance_adapter

EXPOSE 8080

CMD ["flutter", "test", "test/adapter_server_test.dart", "--reporter", "expanded"]
