#!/bin/sh

# Build the orderservice Docker image
docker build -t orderservice .

# Create Docker network, persistent volume
docker network create orderservice-net
docker volume create pgdata_18

# start db
docker run -d \
    --name postgres18-db \
    --network orderservice-net \
    -p 5432:5432 \
    --env-file debug.env \
    -v pgdata_18:/var/lib/postgresql/18/docker \
    postgres:18

# Wait for PostgreSQL to finish starting up
sleep 5

# Start orderservice container
docker run -d \
    --name orderservice \
    --network orderservice-net \
    -p 3000:3000 \
    --env-file debug.env \
    orderservice
