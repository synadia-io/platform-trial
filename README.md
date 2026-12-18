# Synadia Platform Trial

This is the code repository for the [Synadia Platform Trial](https://docs.synadia.com/platform/trial). See the Trial link for
steps to run the trial.

Synadia Platform provides everything you love about NATS.io, packaged with enterprise-grade features. Managed by us or self-hosted.

The Synadia Platform Trial runs these platform components:

- [NATS](https://nats.io) - The core connective technology underlying the platform
- [Control Plane](control-plane): the unified interface (UI and API) for securing, managing, and monitoring NATS deployments
- [Connectors](/connect): production-ready bridges between NATS and MongoDB, Kafka, AWS, GCP, Azure (and more) - managed from Control Plane
- [Workloads](/workloads): NATS-native distributed compute, managed from Control Plane
- [HTTP Gateway](/platform/http-gateway): HTTP calls to NATS endpoints, for fetching data or triggering services
- Schema Registry: versioned schemas stored in JetStream, so publishers and consumers can validate messages (Control Plane V2 only)

The trial runs Control Plane V2 in standalone mode, which does not ask you to log in. Control Plane V2 must be version 2.1.0 or later.

To run Control Plane V2 in managed mode, pass `--managed` to `scripts/bootstrap.sh` or `scripts/start.sh`. The script creates an admin user and prints its username and password at the end.

To run Control Plane V1, pass `--v1` to `scripts/bootstrap.sh` or `scripts/start.sh`.
