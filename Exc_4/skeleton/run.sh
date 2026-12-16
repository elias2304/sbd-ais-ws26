#!/bin/sh
set -e

# Build the orderservice Docker image
echo "Building orderservice image..."
docker build -t orderservice .

# Create Docker network, persistent volume and start PostgreSQL container if not already running
echo "Starting PostgreSQL database container..."
docker network inspect orderservice-net >/dev/null 2>&1 || docker network create orderservice-net
docker volume create pgdata_18

if [ ! "$(docker ps -q -f name=^postgres18-db$)" ]; then
    if [ "$(docker ps -aq -f status=exited -f name=^postgres18-db$)" ]; then
        docker start postgres18-db
    else
        docker run -d \
            --name postgres18-db \
            --network orderservice-net \
            -p 5432:5432 \
            --env-file debug.env \
            -v pgdata_18:/var/lib/postgresql/18/docker \
            postgres:18
    fi
else
    echo "postgres18-db container is already running."
fi
docker network connect orderservice-net postgres18-db 2>/dev/null || true

# Start orderservice container
echo "Starting orderservice container..."
if [ "$(docker ps -aq -f name=^orderservice$)" ]; then
    docker rm -f orderservice
fi

docker run -d \
    --name orderservice \
    --network orderservice-net \
    -p 3000:3000 \
    --env-file debug.env \
    orderservice

echo "Orderservice is running!"